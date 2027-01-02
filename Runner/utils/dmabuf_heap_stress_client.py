#!/usr/bin/env python3
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

"""Concurrency, stability, KPI and ABI client for Linux DMA-BUF heaps.

The client reuses the public UAPI helpers of dmabuf_heap_runner.py and adds
multi-process (fork) clients that share the heap descriptor and shared buffers,
bounded repetition with resource-health sampling, latency/bandwidth sampling
and negative/boundary ABI cases. It needs only the Python 3 standard library.
"""

import argparse
import ctypes
import errno
import fcntl
import json
import mmap
import os
import resource
import select
import signal
import stat
import struct
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import dmabuf_heap_runner as base  # noqa: E402

RECORD = struct.Struct("<QQ")
SYNC_R = base.DMA_BUF_SYNC_READ
SYNC_W = base.DMA_BUF_SYNC_WRITE
SYNC_END = base.DMA_BUF_SYNC_END
DMA_BUF_SET_NAME_B = (
    (1 << base.IOC_DIRSHIFT)
    | (ord("b") << base.IOC_TYPESHIFT)
    | (1 << base.IOC_NRSHIFT)
    | (8 << base.IOC_SIZESHIFT)
)
PROT_RW = mmap.PROT_READ | mmap.PROT_WRITE
SYSFS_BUFFERS = "/sys/kernel/dmabuf/buffers"
DEBUGFS_BUFINFO = "/sys/kernel/debug/dma_buf/bufinfo"
SHARED_BUFFERS = 4
MIB = 1024 * 1024


def log(text):
    print(text, flush=True)


def meminfo():
    """Return /proc/meminfo as {key: kB}."""
    values = {}
    with open("/proc/meminfo", encoding="ascii") as handle:
        for line in handle:
            parts = line.replace(":", " ").split()
            if len(parts) >= 2 and parts[1].isdigit():
                values[parts[0]] = int(parts[1])
    return values


def _sysfs_inodes():
    return {int(n) for n in os.listdir(SYSFS_BUFFERS) if n.isdigit()}


def _debugfs_inodes():
    """Parse the ino column of debugfs bufinfo (dma_buf_debug_show)."""
    inodes = set()
    with open(DEBUGFS_BUFINFO, encoding="utf-8", errors="replace") as handle:
        for line in handle:
            parts = line.rstrip("\n").split("\t")
            if (len(parts) >= 7 and parts[0].isdigit()
                    and parts[5].strip().isdigit()):
                inodes.add(int(parts[5]))
    return inodes


def _pick_buffer_source():
    if os.path.isdir(SYSFS_BUFFERS):
        try:
            _sysfs_inodes()
            return "sysfs", SYSFS_BUFFERS, _sysfs_inodes
        except OSError:
            pass
    try:
        _debugfs_inodes()
        return "debugfs", DEBUGFS_BUFINFO, _debugfs_inodes
    except OSError:
        return "none", "-", None


# Per-buffer evidence: sysfs stats (CONFIG_DMABUF_SYSFS_STATS) list each
# buffer under its inode; debugfs bufinfo (CONFIG_DEBUG_FS) prints the same
# inode per buffer. With neither, only the fd count gates. main() picks the
# source once, before any buffer is allocated or any worker forks.
BUFFER_SOURCE, BUFFER_SOURCE_PATH, _LIVE_INODES = "none", "-", None


def configure_buffer_source(debugfs_root):
    global DEBUGFS_BUFINFO, BUFFER_SOURCE, BUFFER_SOURCE_PATH, _LIVE_INODES
    DEBUGFS_BUFINFO = os.path.join(debugfs_root, "dma_buf", "bufinfo")
    BUFFER_SOURCE, BUFFER_SOURCE_PATH, _LIVE_INODES = _pick_buffer_source()


def live_inodes():
    """Return the inodes of all live dma-bufs, or None without a source."""
    if _LIVE_INODES is None:
        return None
    try:
        return _LIVE_INODES()
    except OSError:
        return None


def buffer_count():
    """Return the system-wide dma-buf count, or -1 without a source."""
    live = live_inodes()
    return -1 if live is None else len(live)


def buffer_inode(fd):
    """Return the dma-buf inode of fd, or -1 without a per-buffer source."""
    if _LIVE_INODES is None:
        return -1
    return os.fstat(fd).st_ino


def snapshot():
    info = meminfo()
    return {
        "fds": base.count_open_fds(),
        "mem_avail_kb": info.get("MemAvailable", -1),
        "sunreclaim_kb": info.get("SUnreclaim", -1),
        "cma_free_kb": info.get("CmaFree", -1),
        "buffers": buffer_count(),
    }


def map_buf(fd, length):
    return mmap.mmap(fd, length, flags=mmap.MAP_SHARED, prot=PROT_RW)


def record_fill(tag, seq, length):
    return RECORD.pack(tag, seq) * (length // RECORD.size)


def check_slice(data, tag, limit, exact_seq=None):
    """Validate one shared slice.

    With exact_seq the slice must be one intact (tag, exact_seq) record run
    (the owner's own slice, or any slice once all writers finished). Without it
    the writer may still be running, so each 16-byte record must be either
    zero or carry the owner tag with a sequence below the limit.
    """
    if exact_seq is not None:
        if data != record_fill(tag, exact_seq, len(data)):
            off = base.first_mismatch(record_fill(tag, exact_seq, len(data)),
                                      data)
            return "slice differs from tag %d seq %d at offset %d" % (
                tag, exact_seq, off)
        return None
    words = memoryview(data).cast("Q")
    tags = set(words[0::2])
    if not tags <= {0, tag}:
        return "foreign tags %s in slice owned by tag %d" % (
            sorted(tags - {0, tag}), tag)
    if max(words[1::2]) >= limit:
        return "sequence %d beyond the %d rounds" % (max(words[1::2]), limit)
    return None


def raise_fd_limit(needed):
    soft, hard = resource.getrlimit(resource.RLIMIT_NOFILE)
    if soft >= needed:
        return soft
    target = needed if hard == resource.RLIM_INFINITY else min(needed, hard)
    try:
        resource.setrlimit(resource.RLIMIT_NOFILE, (target, hard))
    except (ValueError, OSError):
        pass
    return resource.getrlimit(resource.RLIMIT_NOFILE)[0]


# ---------------------------------------------------------------- workers
def worker_main(idx, ctx):
    """Run one concurrent client; returns the result dict."""
    res = {"worker": idx, "pid": os.getpid(), "allocs": 0, "enomem": 0,
           "sync_ops": 0, "rounds": 0, "realloc_zero": 0, "errors": [],
           "inodes": []}
    tag = idx + 1
    size = ctx["size"]
    page = mmap.PAGESIZE
    owned = []
    smaps = []
    zero = bytes(size)
    barrier_sent = False

    def sync(fd, flags):
        base.sync_buffer(fd, flags)
        res["sync_ops"] += 1

    try:
        for i in range(ctx["allocs"]):
            try:
                fd = base.allocate_buffer(ctx["heap_fd"], size)
            except OSError as error:
                if error.errno == errno.ENOMEM and ctx["allow_enomem"]:
                    res["enomem"] += 1
                    break
                raise
            owned.append(fd)
            mapping = map_buf(fd, size)
            try:
                sync(fd, SYNC_R)
                was_zero = mapping[:] == zero
                sync(fd, SYNC_R | SYNC_END)
                if not was_zero:
                    raise RuntimeError("new buffer %d is not zero" % i)
                sync(fd, SYNC_W)
                mapping[:] = record_fill(tag, i, size)
                sync(fd, SYNC_W | SYNC_END)
            finally:
                mapping.close()
            res["allocs"] += 1
            ino = buffer_inode(fd)
            if ino >= 0:
                res["inodes"].append(ino)
        # With a per-buffer source (sysfs stats or debugfs bufinfo) the first
        # worker checks that every buffer it holds is listed under its own
        # inode, which proves the source sees this run's buffers before the
        # parent relies on it for release. One reader is enough: bufinfo is
        # one global listing rebuilt under the dma-buf list lock per read.
        # Other processes' buffers do not move this check.
        missing = []
        if idx == 0 and res["inodes"]:
            live = live_inodes()
            if live is None:
                raise RuntimeError("cannot read %s to check the %d held "
                                   "buffers" % (BUFFER_SOURCE_PATH,
                                                len(res["inodes"])))
            missing = [n for n in res["inodes"] if n not in live]
        if missing:
            raise RuntimeError("%d of %d live buffers missing from %s, first "
                               "inode %d" % (len(missing), len(res["inodes"]),
                                             BUFFER_SOURCE_PATH, missing[0]))
        os.write(ctx["ready_w"], struct.pack("<II", idx, res["allocs"]))
        barrier_sent = True
        select.select([ctx["go_r"]], [], [], ctx["timeout"])
        os.read(ctx["go_r"], 1)

        shared = ctx["shared_fds"]
        smaps = [map_buf(fd, ctx["shared_size"]) for fd in shared]
        rounds = ctx["rounds"]
        for rnd in range(rounds):
            for j, fd in enumerate(shared):
                off = idx * page
                sync(fd, SYNC_W)
                smaps[j][off:off + page] = record_fill(tag, rnd, page)
                sync(fd, SYNC_W | SYNC_END)
                sync(fd, SYNC_R)
                try:
                    for k in range(ctx["workers"]):
                        data = smaps[j][k * page:(k + 1) * page]
                        bad = check_slice(
                            data, k + 1, rounds, rnd if k == idx else None)
                        if bad:
                            raise RuntimeError(
                                "round %d shared %d slice %d: %s"
                                % (rnd, j, k, bad))
                finally:
                    sync(fd, SYNC_R | SYNC_END)
            res["rounds"] = rnd + 1

        for i, fd in enumerate(owned):
            mapping = map_buf(fd, size)
            try:
                sync(fd, SYNC_R)
                data = mapping[:]
                sync(fd, SYNC_R | SYNC_END)
            finally:
                mapping.close()
            if data != record_fill(tag, i, size):
                off = base.first_mismatch(record_fill(tag, i, size), data)
                raise RuntimeError(
                    "private buffer %d corrupted at offset %d" % (i, off))

        while owned:
            fd = owned.pop()
            os.close(fd)
            if not base.verify_closed_fd(fd):
                raise RuntimeError("fd %d still valid after close" % fd)
        extra = []
        try:
            for _ in range(min(ctx["allocs"], 8)):
                try:
                    fd = base.allocate_buffer(ctx["heap_fd"], size)
                except OSError as error:
                    if error.errno == errno.ENOMEM and ctx["allow_enomem"]:
                        break
                    raise
                extra.append(fd)
                mapping = map_buf(fd, size)
                try:
                    sync(fd, SYNC_R)
                    was_zero = mapping[:] == zero
                    sync(fd, SYNC_R | SYNC_END)
                finally:
                    mapping.close()
                if not was_zero:
                    raise RuntimeError(
                        "recycled buffer carries stale data (not zeroed)")
                res["realloc_zero"] += 1
        finally:
            for fd in extra:
                os.close(fd)
    except Exception as error:  # noqa: BLE001
        res["errors"].append(str(error))
        if not barrier_sent:
            try:
                os.write(ctx["ready_w"],
                         struct.pack("<II", idx, res["allocs"]))
            except OSError:
                pass
    finally:
        for mapping in smaps:
            try:
                mapping.close()
            except (BufferError, OSError):
                pass
        for fd in owned:
            try:
                os.close(fd)
            except OSError:
                pass
        with open(ctx["result_path"], "w", encoding="utf-8") as handle:
            json.dump(res, handle)
    return res


# ---------------------------------------------------------------- one cycle
def run_cycle(args, workers, workdir, tag_name):
    """One concurrent cycle. Returns (info dict, error string or None)."""
    page = mmap.PAGESIZE
    info = {"cycle": tag_name, "workers": workers, "allocs_requested": args.allocs}
    allocs = args.allocs
    avail_kb = meminfo().get("MemAvailable", 0)
    if args.heap_class == "system" and avail_kb > 0:
        budget = avail_kb * 1024 * args.mem_budget_pct // 100
        per_worker = max(1, budget // (workers * args.size))
        if per_worker < allocs:
            allocs = per_worker
            info["allocs_reduced_for_memory"] = "yes"
    info["allocs"] = allocs
    shared_size = max(args.size, workers * page)
    shared_size = (shared_size + page - 1) // page * page
    need_fds = allocs + SHARED_BUFFERS + 64
    info["fd_limit"] = raise_fd_limit(need_fds + 64)
    if info["fd_limit"] < need_fds + 16:
        return info, "RLIMIT_NOFILE %d too low for %d buffers" % (
            info["fd_limit"], allocs)

    before = snapshot()
    info["before"] = before
    heap_fd = -1
    shared_fds = []
    pids = {}
    error = None
    ready_r, ready_w = os.pipe()
    go_r, go_w = os.pipe()
    sums = {"allocs": 0}
    own_inodes = []
    try:
        heap_fd = os.open(args.heap, os.O_RDWR | os.O_CLOEXEC)
        for _ in range(SHARED_BUFFERS):
            fd = base.allocate_buffer(heap_fd, shared_size)
            shared_fds.append(fd)
            ino = buffer_inode(fd)
            if ino >= 0:
                own_inodes.append(ino)
            shared_map = map_buf(fd, shared_size)
            try:
                base.sync_buffer(fd, SYNC_R)
                zero_ok = shared_map[:] == bytes(shared_size)
                base.sync_buffer(fd, SYNC_R | SYNC_END)
            finally:
                shared_map.close()
            if not zero_ok:
                raise RuntimeError("new shared buffer is not zero")
        ctx = {"heap_fd": heap_fd, "shared_fds": shared_fds,
               "shared_size": shared_size, "size": args.size,
               "allocs": allocs, "rounds": args.rounds,
               "workers": workers, "allow_enomem": args.allow_enomem,
               "ready_w": ready_w, "go_r": go_r, "timeout": args.timeout}
        started = time.monotonic()
        sys.stdout.flush()
        for idx in range(workers):
            ctx["result_path"] = os.path.join(
                workdir, "worker-%s-%d.json" % (tag_name, idx))
            pid = os.fork()
            if pid == 0:
                code = 1
                try:
                    os.close(go_w)
                    os.close(ready_r)
                    result = worker_main(idx, ctx)
                    code = 1 if result["errors"] else 0
                finally:
                    os._exit(code)
            pids[pid] = idx
        os.close(ready_w)
        ready_w = -1
        os.close(go_r)
        go_r = -1

        deadline = started + args.timeout
        frames = 0
        buf = b""
        while frames < workers:
            wait = deadline - time.monotonic()
            if wait <= 0:
                raise RuntimeError(
                    "timeout: %d of %d workers reached the barrier"
                    % (frames, workers))
            if not select.select([ready_r], [], [], wait)[0]:
                continue
            chunk = os.read(ready_r, 8 * workers)
            if not chunk:
                break
            buf += chunk
            while len(buf) >= 8:
                _, count = struct.unpack("<II", buf[:8])
                buf = buf[8:]
                sums["allocs"] += count
                frames += 1
        info["peak"] = snapshot()
        info["alloc_phase_s"] = round(time.monotonic() - started, 3)
        info["buffers_held"] = sums["allocs"] + SHARED_BUFFERS
        if sums["allocs"] == 0:
            raise RuntimeError("no worker obtained a single buffer")
        # The system-wide sysfs count moves with other dma-buf users, so it
        # is reported only; each worker checks its own inodes instead.
        os.close(go_w)
        go_w = -1

        statuses = {}
        while pids:
            if time.monotonic() > deadline:
                raise RuntimeError("timeout: workers still running: %s"
                                   % sorted(pids.values()))
            done, status = os.waitpid(-1, os.WNOHANG)
            if done == 0:
                time.sleep(0.05)
                continue
            idx_done = pids.pop(done)
            statuses[idx_done] = status
            if os.WIFSIGNALED(status):
                log("DMABUF_CRASH pid=%d worker=%d signal=%d" % (
                    done, idx_done, os.WTERMSIG(status)))
        info["run_s"] = round(time.monotonic() - started, 3)

        worker_rows = []
        fail_parts = []
        for idx in range(workers):
            path = os.path.join(workdir, "worker-%s-%d.json" % (tag_name, idx))
            try:
                with open(path, encoding="utf-8") as handle:
                    row = json.load(handle)
            except (OSError, ValueError) as exc:
                fail_parts.append("worker %d no result (%s, status=%s)"
                                  % (idx, exc, statuses.get(idx)))
                continue
            worker_rows.append(row)
            own_inodes.extend(row.get("inodes", []))
            if row["errors"] or statuses.get(idx) != 0:
                fail_parts.append("worker %d: %s status=%s" % (
                    idx, "; ".join(row["errors"]), statuses.get(idx)))
            if row["rounds"] != args.rounds and not row["errors"]:
                fail_parts.append("worker %d ran %d of %d rounds" % (
                    idx, row["rounds"], args.rounds))
        info["worker_rows"] = worker_rows
        if fail_parts:
            raise RuntimeError(" | ".join(fail_parts))

        for j, fd in enumerate(shared_fds):
            mapping = map_buf(fd, shared_size)
            try:
                base.sync_buffer(fd, SYNC_R)
                for k in range(workers):
                    bad = check_slice(
                        mapping[k * page:(k + 1) * page], k + 1,
                        args.rounds, args.rounds - 1)
                    if bad:
                        raise RuntimeError(
                            "final shared %d slice %d: %s" % (j, k, bad))
                base.sync_buffer(fd, SYNC_R | SYNC_END)
            finally:
                mapping.close()
    except Exception as exc:  # noqa: BLE001
        error = str(exc)
    finally:
        for pid in list(pids):
            try:
                os.kill(pid, signal.SIGKILL)
                os.waitpid(pid, 0)
            except OSError:
                pass
        for fd in (go_w, go_r, ready_w, ready_r):
            if fd >= 0:
                try:
                    os.close(fd)
                except OSError:
                    pass
        for fd in shared_fds:
            try:
                os.close(fd)
            except OSError:
                pass
        if heap_fd >= 0:
            try:
                os.close(heap_fd)
            except OSError:
                pass

    # recovery: descriptors must return and every buffer of this cycle must
    # leave the per-buffer source once released; system-wide counts are
    # reported only.
    info["own_inodes"] = len(own_inodes)
    deadline = time.monotonic() + args.recover_seconds
    while True:
        after = snapshot()
        problems = []
        if before["fds"] >= 0 and after["fds"] != before["fds"]:
            problems.append("fds %d->%d" % (before["fds"], after["fds"]))
        live = live_inodes() if own_inodes else set()
        alive = [] if live is None else [n for n in own_inodes if n in live]
        if live is None:
            problems.append("cannot read %s to check %d released buffers" % (
                BUFFER_SOURCE_PATH, len(own_inodes)))
        elif alive:
            problems.append("%d of %d released buffers still in %s, first "
                            "inode %d" % (len(alive), len(own_inodes),
                                          BUFFER_SOURCE_PATH, alive[0]))
        if not problems or time.monotonic() >= deadline:
            break
        time.sleep(0.5)
    info["after"] = after
    # MemAvailable is system-wide (page cache, services, zram): report only.
    log("DMABUF_RECOVERY fds=%s->%s own_buffers_checked=%d source=%s "
        "system_buffers=%s->%s MemAvailable_kB=%s->%s "
        "(system-wide counts reported, not a gate) problems=%s" % (
            before["fds"], after["fds"], len(own_inodes), BUFFER_SOURCE,
            before["buffers"], after["buffers"],
            before["mem_avail_kb"], after["mem_avail_kb"],
            "; ".join(problems) or "none"))
    if problems and error is None:
        error = "resources not recovered: " + "; ".join(problems)
    elif problems:
        error += " | resources not recovered: " + "; ".join(problems)
    return info, error


def effective_workers(args):
    if args.workers > 0:
        return args.workers
    try:
        online = len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        online = os.cpu_count() or 1
    return max(2, 2 * online)


def print_cycle(info):
    log("DMABUF_CYCLE cycle=%s workers=%d allocs=%d/%s buffers_held=%s "
        "alloc_phase_s=%s run_s=%s fds=%s->%s buffers=%s->peak %s->%s "
        "MemAvail_kB=%s->peak %s->%s SUnreclaim_kB=%s->%s" % (
            info["cycle"], info["workers"], info["allocs"],
            info["allocs_requested"], info.get("buffers_held", "n/a"),
            info.get("alloc_phase_s", "n/a"), info.get("run_s", "n/a"),
            info["before"]["fds"], info.get("after", {}).get("fds"),
            info["before"]["buffers"], info.get("peak", {}).get("buffers"),
            info.get("after", {}).get("buffers"),
            info["before"]["mem_avail_kb"],
            info.get("peak", {}).get("mem_avail_kb"),
            info.get("after", {}).get("mem_avail_kb"),
            info["before"]["sunreclaim_kb"],
            info.get("after", {}).get("sunreclaim_kb")))
    log("DMABUF_CMA cycle=%s CmaFree_kB=%s->peak %s->%s (reported, not a gate)"
        % (info["cycle"], info["before"]["cma_free_kb"],
           info.get("peak", {}).get("cma_free_kb"),
           info.get("after", {}).get("cma_free_kb")))
    for row in info.get("worker_rows", []):
        log("DMABUF_WORKER cycle=%s worker=%d pid=%d allocs=%d enomem=%d "
            "sync_ops=%d rounds=%d realloc_zero=%d errors=%s" % (
                info["cycle"], row["worker"], row["pid"], row["allocs"],
                row["enomem"], row["sync_ops"], row["rounds"],
                row["realloc_zero"], "; ".join(row["errors"]) or "none"))


def mode_concurrency(args, report):
    workers = effective_workers(args)
    report["workers"] = workers
    info, error = run_cycle(args, workers, args.workdir, "1")
    print_cycle(info)
    for key in ("allocs", "buffers_held", "alloc_phase_s", "run_s"):
        report[key] = info.get(key, "n/a")
    report["allocs_reduced_for_memory"] = info.get(
        "allocs_reduced_for_memory", "no")
    for stage in ("before", "peak", "after"):
        for key, value in info.get(stage, {}).items():
            report["%s_%s" % (stage, key)] = value
    report["enomem_total"] = sum(
        r["enomem"] for r in info.get("worker_rows", []))
    report["sync_ops_total"] = sum(
        r["sync_ops"] for r in info.get("worker_rows", []))
    return error


def mode_stability(args, report):
    workers = effective_workers(args)
    report["workers"] = workers
    start = time.monotonic()
    rows = []
    iteration = 0
    error = None
    while True:
        iteration += 1
        if args.duration > 0:
            elapsed = time.monotonic() - start
            if elapsed >= args.duration and iteration > 1:
                iteration -= 1
                break
            # A new cycle must finish, recovery included, before the caller's
            # timeout kills the client; the last cycle length is the estimate.
            need = (rows[-1].get("run_s", 0) if rows else 0) + args.recover_seconds
            if rows and elapsed + need >= args.timeout:
                log("DMABUF_NOTE stopping after %d iterations at %.1f s: the "
                    "next cycle (%.1f s with recovery) would reach the %d s "
                    "timeout before the %d s duration" % (
                        iteration - 1, elapsed, need, args.timeout,
                        args.duration))
                iteration -= 1
                break
        elif iteration > args.iterations:
            iteration -= 1
            break
        info, error = run_cycle(args, workers, args.workdir, str(iteration))
        print_cycle(info)
        rows.append(info)
        if error:
            error = "iteration %d: %s" % (iteration, error)
            break
    report["iterations_done"] = len(rows)
    report["elapsed_s"] = round(time.monotonic() - start, 1)
    for number, info in enumerate(rows, 1):
        report["iter%03d" % number] = (
            "fds=%s buffers=%s mem_avail_kb=%s sunreclaim_kb=%s run_s=%s" % (
                info["after"]["fds"], info["after"]["buffers"],
                info["after"]["mem_avail_kb"], info["after"]["sunreclaim_kb"],
                info.get("run_s")))
    if error is None and rows:
        first, last = rows[0], rows[-1]
        tol = args.mem_tolerance_mib * 1024
        drift_mem = first["after"]["mem_avail_kb"] - last["after"]["mem_avail_kb"]
        drift_slab = last["after"]["sunreclaim_kb"] - first["after"]["sunreclaim_kb"]
        report["mem_avail_drift_kb"] = drift_mem
        report["sunreclaim_growth_kb"] = drift_slab
        log("DMABUF_DRIFT iterations=%d MemAvailable_loss_kB=%d "
            "SUnreclaim_growth_kB=%d tolerance_kB=%d" % (
                len(rows), drift_mem, drift_slab, tol))
        # MemAvailable and SUnreclaim are system-wide, so other kernel
        # consumers move them; both are reported only. The fd count and,
        # with a per-buffer source, this run's own buffer inodes checked every
        # iteration are the leak gates.
        if drift_slab > tol:
            log("DMABUF_NOTE SUnreclaim grew %d kB (> %d kB), reported only: "
                "system-wide counter, not a dma-buf leak gate" % (
                    drift_slab, tol))
    elif not rows:
        error = "no iteration ran"
    return error


# ---------------------------------------------------------------- KPI
def median(values):
    ordered = sorted(values)
    mid = len(ordered) // 2
    if len(ordered) % 2:
        return ordered[mid]
    return (ordered[mid - 1] + ordered[mid]) / 2.0


def mode_kpi(args, report):
    size = args.size
    pattern = bytes(((i * 37 + 11) & 0xFF) for i in range(4096)) * (size // 4096)
    metrics = {"alloc_us": [], "mmap_us": [], "sync_start_us": [],
               "sync_end_us": [], "write_mibps": [], "read_mibps": [],
               "close_us": []}
    heap_fd = os.open(args.heap, os.O_RDWR | os.O_CLOEXEC)
    error = None
    try:
        for number in range(args.warmup + args.samples):
            t0 = time.perf_counter_ns()
            fd = base.allocate_buffer(heap_fd, size)
            t1 = time.perf_counter_ns()
            mapping = map_buf(fd, size)
            t2 = time.perf_counter_ns()
            try:
                base.sync_buffer(fd, SYNC_W)
                t3 = time.perf_counter_ns()
                mapping[:] = pattern
                t4 = time.perf_counter_ns()
                base.sync_buffer(fd, SYNC_W | SYNC_END)
                t5 = time.perf_counter_ns()
                base.sync_buffer(fd, SYNC_R)
                t6 = time.perf_counter_ns()
                data = mapping[:]
                t7 = time.perf_counter_ns()
                base.sync_buffer(fd, SYNC_R | SYNC_END)
            finally:
                mapping.close()
            t8 = time.perf_counter_ns()
            os.close(fd)
            t9 = time.perf_counter_ns()
            if data != pattern:
                error = "sample %d: readback mismatch, KPI data invalid" % number
                break
            if number < args.warmup:
                continue
            metrics["alloc_us"].append((t1 - t0) / 1e3)
            metrics["mmap_us"].append((t2 - t1) / 1e3)
            metrics["sync_start_us"].append((t3 - t2) / 1e3)
            metrics["sync_end_us"].append((t5 - t4) / 1e3)
            metrics["write_mibps"].append(size / MIB / ((t4 - t3) / 1e9))
            metrics["read_mibps"].append(size / MIB / ((t7 - t6) / 1e9))
            metrics["close_us"].append((t9 - t8) / 1e3)
            log("DMABUF_SAMPLE n=%d alloc_us=%.1f mmap_us=%.1f "
                "sync_start_us=%.1f sync_end_us=%.1f write_MiBps=%.1f "
                "read_MiBps=%.1f close_us=%.1f" % (
                    number - args.warmup + 1, metrics["alloc_us"][-1],
                    metrics["mmap_us"][-1], metrics["sync_start_us"][-1],
                    metrics["sync_end_us"][-1], metrics["write_mibps"][-1],
                    metrics["read_mibps"][-1], metrics["close_us"][-1]))
    except OSError as exc:
        error = "KPI sample failed: %s" % exc
    finally:
        os.close(heap_fd)
    report["size_bytes"] = size
    report["warmup"] = args.warmup
    report["samples"] = len(metrics["alloc_us"])
    if error is None and len(metrics["alloc_us"]) != args.samples:
        error = "collected %d of %d samples" % (
            len(metrics["alloc_us"]), args.samples)
    goals = {"alloc_us": ("max", args.max_alloc_us),
             "sync_end_us": ("max", args.max_sync_end_us),
             "write_mibps": ("min", args.min_write_mibps),
             "read_mibps": ("min", args.min_read_mibps)}
    misses = []
    log("DMABUF_KPI metric            unit  median       min          max")
    for name, values in metrics.items():
        if not values:
            continue
        unit = name.rsplit("_", 1)[1] if name.endswith("_us") else "MiB/s"
        med, low, high = median(values), min(values), max(values)
        report["kpi.%s" % name] = "median=%.2f min=%.2f max=%.2f unit=%s" % (
            med, low, high, unit)
        log("DMABUF_KPI %-18s %-5s %-12.2f %-12.2f %.2f" % (
            name, unit, med, low, high))
        kind, goal = goals.get(name, ("", 0))
        if goal > 0:
            bad = med > goal if kind == "max" else med < goal
            if bad:
                misses.append("%s median %.2f vs %s goal %s" % (
                    name, med, kind, goal))
    if misses and error is None:
        error = "KPI goal missed: " + "; ".join(misses)
    return error


# ---------------------------------------------------------------- ABI
class Abi:
    def __init__(self, heap_path, size, heap_class="system"):
        self.heap = heap_path
        self.size = size
        self.heap_class = heap_class
        self.heap_fd = os.open(heap_path, os.O_RDWR | os.O_CLOEXEC)
        self.results = []

    def record(self, name, status, reason):
        self.results.append((name, status, reason))
        log("DMABUF_CASE %s %s %s" % (name, status, reason))

    def run(self, name, func):
        try:
            outcome = func()
        except Exception as exc:  # noqa: BLE001
            self.record(name, "FAIL", "exception %s" % exc)
            return
        if outcome is None:
            self.record(name, "PASS", "ok")
        elif outcome.startswith("SKIP:"):
            self.record(name, "SKIP", outcome[5:].strip())
        else:
            self.record(name, "FAIL", outcome)

    def alloc_raw(self, length, fd=0, fd_flags=None, heap_flags=0):
        if fd_flags is None:
            fd_flags = os.O_RDWR | os.O_CLOEXEC
        request = bytearray(struct.pack(
            base.DMA_HEAP_ALLOCATION_FORMAT, length, fd, fd_flags, heap_flags))
        try:
            fcntl.ioctl(self.heap_fd, base.DMA_HEAP_IOCTL_ALLOC, request, True)
        except OSError as exc:
            return -1, exc.errno
        return struct.unpack(base.DMA_HEAP_ALLOCATION_FORMAT, request)[1], 0

    def expect_alloc_errno(self, label, allowed, **kwargs):
        length = kwargs.pop("length", self.size)
        fd, err = self.alloc_raw(length, **kwargs)
        if fd >= 0:
            os.close(fd)
            return "%s unexpectedly succeeded" % label
        if err not in allowed:
            return "%s errno=%s(%d) expected one of %s" % (
                label, errno.errorcode.get(err, "?"), err,
                [errno.errorcode[a] for a in allowed])
        return None

    def new_buf(self, length=None):
        return base.allocate_buffer(self.heap_fd, length or self.size)

    # cases ---------------------------------------------------------------
    def c_zero_length(self):
        return self.expect_alloc_errno("len=0", (errno.EINVAL,), length=0)

    def c_fd_field_set(self):
        return self.expect_alloc_errno("fd!=0 in request", (errno.EINVAL,),
                                       fd=7)

    def c_bad_fd_flags(self):
        return self.expect_alloc_errno(
            "invalid fd_flags", (errno.EINVAL,), fd_flags=0x40000000)

    def c_bad_heap_flags(self):
        return self.expect_alloc_errno(
            "nonzero heap_flags", (errno.EINVAL,), heap_flags=1)

    def c_huge_length(self):
        if self.heap_class == "system":
            # system_heap_allocate() (drivers/dma-buf/heaps/system_heap.c) has
            # no upper bound on len: it allocates pages until the request is
            # satisfied, so an impossible length drives the whole board into
            # the OOM killer instead of returning an errno (seen on every CI
            # board in LAVA job logs). Only CMA/carve-out heaps reject it.
            try:
                heaps = ",".join(sorted(os.listdir(os.path.dirname(self.heap))))
            except OSError:
                heaps = "unreadable"
            log("alloc_oversize not runnable: heap=%s class=system; heaps "
                "in %s: %s; only CMA/carve-out heaps are tested"
                % (self.heap, os.path.dirname(self.heap), heaps))
            return ("SKIP: system heap %s has no length ceiling, an oversize "
                    "request would exhaust system memory (OOM) instead of "
                    "failing with an errno" % self.heap)
        return self.expect_alloc_errno(
            "len=2^62", (errno.ENOMEM, errno.EINVAL, errno.E2BIG, errno.EFBIG),
            length=1 << 62)

    def c_len_wraps_page_align(self):
        # dma_heap_buffer_alloc() rounds len up with PAGE_ALIGN() and rejects
        # a result of 0, so the largest u64 length wraps and must fail with
        # EINVAL before the heap allocates anything (safe on every heap).
        return self.expect_alloc_errno(
            "len=2^64-1 (PAGE_ALIGN wraps to 0)", (errno.EINVAL,),
            length=(1 << 64) - 1)

    def c_rounding_and_llseek(self):
        # Boundary lengths around one page: the buffer size seen through
        # SEEK_END is the request rounded up to a whole page.
        page = mmap.PAGESIZE
        for length in (1, page - 1, page, page + 1, 3 * page + 1):
            want = (length + page - 1) // page * page
            fd = self.new_buf(length)
            try:
                end = os.lseek(fd, 0, os.SEEK_END)
                os.lseek(fd, 0, os.SEEK_SET)
            finally:
                os.close(fd)
            if end != want:
                return "%d-byte alloc has size %d, expected %d" % (
                    length, end, want)
        return None

    def c_sync_invalid(self):
        fd = self.new_buf()
        try:
            for flags in (0, SYNC_END, 0x8 | SYNC_R, 1 << 40):
                try:
                    base.sync_buffer(fd, flags)
                except OSError as exc:
                    if exc.errno != errno.EINVAL:
                        return "sync flags=%#x errno=%d, expected EINVAL" % (
                            flags, exc.errno)
                else:
                    return "sync flags=%#x unexpectedly succeeded" % flags
        finally:
            os.close(fd)
        return None

    def c_mmap_beyond_size(self):
        libc = ctypes.CDLL(None, use_errno=True)
        libc.mmap.restype = ctypes.c_void_p
        libc.mmap.argtypes = [ctypes.c_void_p, ctypes.c_size_t, ctypes.c_int,
                              ctypes.c_int, ctypes.c_int, ctypes.c_long]
        libc.munmap.argtypes = [ctypes.c_void_p, ctypes.c_size_t]
        fd = self.new_buf()
        try:
            length = self.size + mmap.PAGESIZE
            addr = libc.mmap(None, length, PROT_RW, mmap.MAP_SHARED, fd, 0)
            if addr != ctypes.c_void_p(-1).value:
                libc.munmap(addr, length)
                return "mmap beyond buffer size succeeded"
            err = ctypes.get_errno()
            if err != errno.EINVAL:
                return "mmap beyond buffer size errno=%d, expected EINVAL" % err
        finally:
            os.close(fd)
        return None

    def c_readonly_fd_write_map(self):
        fd, err = self.alloc_raw(self.size, fd_flags=os.O_RDONLY | os.O_CLOEXEC)
        if fd < 0:
            return "SKIP: heap rejects O_RDONLY fd_flags errno=%d" % err
        try:
            try:
                mapping = map_buf(fd, self.size)
            except (OSError, ValueError, PermissionError) as exc:
                code = getattr(exc, "errno", None)
                if code in (errno.EACCES, errno.EPERM):
                    return None
                return "writable map of O_RDONLY buffer failed with %s" % exc
            mapping.close()
            return "writable shared map of an O_RDONLY buffer succeeded"
        finally:
            os.close(fd)

    def c_name_and_fdinfo(self):
        path = "/proc/self/fdinfo/%d"
        fd = self.new_buf()
        try:
            try:
                with open(path % fd, encoding="ascii", errors="replace") as h:
                    text = h.read()
            except OSError:
                return "SKIP: /proc fdinfo unavailable"
            if "size:" not in text:
                return "SKIP: fdinfo lacks dma-buf fields"
            fields = dict(line.split(":", 1) for line in text.splitlines()
                          if ":" in line)
            if int(fields["size"].strip()) != self.size:
                return "fdinfo size %s != %d" % (fields["size"].strip(),
                                                  self.size)
            name = b"testkit-dmabuf-abi\0"
            try:
                fcntl.ioctl(fd, DMA_BUF_SET_NAME_B, name)
            except OSError as exc:
                return "DMA_BUF_SET_NAME errno=%d" % exc.errno
            with open(path % fd, encoding="ascii", errors="replace") as h:
                text = h.read()
            if "testkit-dmabuf-abi" not in text:
                return "name not visible in fdinfo: %r" % text[:200]
            try:
                fcntl.ioctl(fd, DMA_BUF_SET_NAME_B, b"x" * 64 + b"\0")
            except OSError as exc:
                if exc.errno not in (errno.EINVAL, errno.ERANGE):
                    return "over-long name errno=%d" % exc.errno
            else:
                return "over-long (64 byte) name accepted"
        finally:
            os.close(fd)
        return None

    def run_all(self):
        cases = [
            ("alloc_zero_length", self.c_zero_length),
            ("alloc_fd_field_set", self.c_fd_field_set),
            ("alloc_invalid_fd_flags", self.c_bad_fd_flags),
            ("alloc_invalid_heap_flags", self.c_bad_heap_flags),
            ("alloc_oversize", self.c_huge_length),
            ("alloc_len_wraps_page_align", self.c_len_wraps_page_align),
            ("alloc_rounding_llseek", self.c_rounding_and_llseek),
            ("sync_invalid_flags", self.c_sync_invalid),
            ("mmap_beyond_size", self.c_mmap_beyond_size),
            ("readonly_fd_writable_map", self.c_readonly_fd_write_map),
            ("set_name_fdinfo", self.c_name_and_fdinfo),
        ]
        for name, func in cases:
            self.run(name, func)
        os.close(self.heap_fd)


def mode_abi(args, report):
    fds_before = base.count_open_fds()
    abi = Abi(args.heap, args.size, args.heap_class)
    abi.run_all()
    fds_after = base.count_open_fds()
    for name, status, reason in abi.results:
        report["case.%s" % name] = "%s\t%s" % (status, reason)
    report["cases"] = len(abi.results)
    fails = [n for n, s, _ in abi.results if s == "FAIL"]
    if fds_before >= 0 and fds_before != fds_after:
        return "descriptor leak in client %d->%d" % (fds_before, fds_after)
    if fails:
        return "failed cases: " + ",".join(fails)
    if not any(s == "PASS" for _, s, _ in abi.results):
        return "no ABI case passed"
    return None


# ---------------------------------------------------------------- main
def parse_args(argv):
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--mode", required=True,
                   choices=("concurrency", "stability", "kpi", "abi"))
    p.add_argument("--heap", required=True)
    p.add_argument("--report", required=True)
    p.add_argument("--workdir", default="")
    p.add_argument("--debugfs-root", default="/sys/kernel/debug",
                   help="debugfs mount used for dma_buf/bufinfo when sysfs "
                   "buffer stats are absent")
    p.add_argument("--size", type=int, default=65536)
    p.add_argument("--workers", type=int, default=0)
    p.add_argument("--allocs", type=int, default=150)
    p.add_argument("--rounds", type=int, default=8)
    p.add_argument("--iterations", type=int, default=5)
    p.add_argument("--duration", type=int, default=0)
    p.add_argument("--timeout", type=int, default=120)
    p.add_argument("--heap-class", default="system",
                   choices=("system", "cma"))
    p.add_argument("--allow-enomem", type=int, default=0)
    p.add_argument("--mem-tolerance-mib", type=int, default=64)
    p.add_argument("--mem-budget-pct", type=int, default=40)
    p.add_argument("--recover-seconds", type=int, default=15)
    p.add_argument("--warmup", type=int, default=3)
    p.add_argument("--samples", type=int, default=15)
    p.add_argument("--max-alloc-us", type=float, default=0)
    p.add_argument("--max-sync-end-us", type=float, default=0)
    p.add_argument("--min-write-mibps", type=float, default=0)
    p.add_argument("--min-read-mibps", type=float, default=0)
    return p.parse_args(argv)


def main(argv):
    args = parse_args(argv)
    # Only the concurrency cycle (concurrency and stability modes) checks
    # its own buffers; KPI and ABI gate on the descriptor count alone.
    cycle_mode = args.mode in ("concurrency", "stability")
    if cycle_mode:
        configure_buffer_source(args.debugfs_root)
    log("DMABUF_CLIENT pid=%d mode=%s heap=%s buffer_source=%s path=%s" % (
        os.getpid(), args.mode, args.heap,
        BUFFER_SOURCE if cycle_mode else "unused", BUFFER_SOURCE_PATH))
    if cycle_mode and BUFFER_SOURCE == "none":
        log("DMABUF_NOTE no per-buffer source (%s or %s readable): only the "
            "fd count gates buffer release" % (SYSFS_BUFFERS, DEBUGFS_BUFINFO))
    report = {"status": "UNKNOWN", "reason": "not-run", "mode": args.mode,
              "heap": args.heap, "size_bytes": args.size}
    page = mmap.PAGESIZE
    if args.size <= 0 or args.size % page or args.size > 64 * MIB:
        report.update(status="FAIL", reason="size-not-page-aligned-in-range")
        base.write_report(args.report, report)
        log("DMABUF_STRESS status=FAIL reason=bad-size")
        return 1
    if not os.path.exists(args.heap) or not stat.S_ISCHR(
            os.stat(args.heap).st_mode):
        report.update(status="SKIP", reason="heap-device-absent")
        base.write_report(args.report, report)
        log("DMABUF_STRESS status=SKIP reason=heap-device-absent heap=%s"
            % args.heap)
        return 2
    if not args.workdir:
        args.workdir = os.path.dirname(os.path.abspath(args.report))
    os.makedirs(args.workdir, exist_ok=True)
    handlers = {"concurrency": mode_concurrency, "stability": mode_stability,
                "kpi": mode_kpi, "abi": mode_abi}
    try:
        error = handlers[args.mode](args, report)
    except Exception as exc:  # noqa: BLE001
        error = "unexpected %s: %s" % (type(exc).__name__, exc)
    if error:
        report.update(status="FAIL", reason=error)
    else:
        report.update(status="PASS", reason="%s-verified" % args.mode)
    base.write_report(args.report, report)
    log("DMABUF_STRESS status=%s mode=%s heap=%s reason=%s" % (
        report["status"], args.mode, args.heap, report["reason"]))
    return 0 if not error else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
