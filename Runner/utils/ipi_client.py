#!/usr/bin/env python3
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
"""Inter-processor interrupt probes through /proc/interrupts.

  inventory --cpus LIST            list the arm64 IPI rows of /proc/interrupts
                                   and check every CPU of LIST has a column
  pingpong --cpus LIST --rounds N  for every ordered CPU pair (a, b), a pinned
                                   waker on a and a pinned sleeper on b pass
                                   a byte through two pipes N times; the IPI
                                   counters of b are compared before and after
  membarrier --cpus LIST --calls M a process runs a busy thread on every CPU
                                   of LIST but the issuer and the issuer calls
                                   membarrier(PRIVATE_EXPEDITED) M times; the
                                   IPI counters of every busy CPU are compared.
                                   Two issuers cover every CPU of LIST.

IPI rows are classified by their name: resched ("Rescheduling"), func
("Function call"), stop, timer, irqwork, wakeup and other. Every command
prints one "<TAG> key=value ..." line per result on stdout and exits 0 when
it could measure, 2 when it could not run and 3 when the kernel does not
offer the interface (the caller SKIPs). Verdicts are the caller's.
"""

import argparse
import ctypes
import os
import re
import signal
import sys
import threading
import time

SYSCALL_MEMBARRIER = {"aarch64": 283, "arm64": 283, "x86_64": 324, "riscv64": 283}
MEMBARRIER_CMD_PRIVATE_EXPEDITED = 1 << 3
MEMBARRIER_CMD_REGISTER_PRIVATE_EXPEDITED = 1 << 4
KINDS = (
    ("resched", re.compile(r"reschedul", re.I)),
    ("func", re.compile(r"function call", re.I)),
    ("stop", re.compile(r"cpu stop", re.I)),
    ("timer", re.compile(r"timer broadcast", re.I)),
    ("irqwork", re.compile(r"irq work", re.I)),
    ("wakeup", re.compile(r"cpu wake", re.I)),
)
ALL_KINDS = [k for k, _ in KINDS] + ["other"]


class Timeout(Exception):
    pass


def kind_of(name):
    for kind, rx in KINDS:
        if rx.search(name):
            return kind
    return "other"


def parse_cpus(text):
    cpus = []
    for part in text.replace(" ", "").split(","):
        if not part:
            continue
        lo, _, hi = part.partition("-")
        cpus.extend(range(int(lo), int(hi or lo) + 1))
    return sorted(set(cpus))


def read_ipi(path=None):
    """Return (header cpu list, rows) with rows = [(label, name, {cpu: n})]."""
    with open(path or PROC_INTERRUPTS) as fh:
        lines = fh.read().splitlines()
    if not lines:
        return [], []
    header = [int(t[3:]) for t in lines[0].split() if re.fullmatch(r"CPU\d+", t)]
    rows = []
    for line in lines[1:]:
        m = re.match(r"\s*(IPI\d+):\s+(.*)$", line)
        if not m:
            continue
        toks = m.group(2).split()
        counts = []
        for tok in toks:
            if not tok.isdigit():
                break
            counts.append(int(tok))
        name = " ".join(toks[len(counts):])
        # the counters hold one column per CPU of the header; any shorter row
        # leaves the trailing CPUs without a count
        rows.append((m.group(1), name, dict(zip(header, counts))))
    return header, rows


def totals(cpus, path=None):
    """Per CPU and kind IPI counts: {cpu: {kind: n}}."""
    _, rows = read_ipi(path)
    out = {c: {k: 0 for k in ALL_KINDS} for c in cpus}
    for _, name, per in rows:
        kind = kind_of(name)
        for c in cpus:
            out[c][kind] += per.get(c, 0)
    return out


def delta(before, after, cpu):
    return {k: after[cpu][k] - before[cpu][k] for k in ALL_KINDS}


def fmt_delta(d):
    return " ".join("%s=%d" % (k, d[k]) for k in ("resched", "func", "wakeup"))


def cmd_inventory(args):
    cpus = parse_cpus(args.cpus)
    header, rows = read_ipi()
    print("INV-HEADER cpus=%s" % ",".join(str(c) for c in header))
    for label, name, per in rows:
        print("INV-ROW label=%s kind=%s columns=%d name=%s"
              % (label, kind_of(name), len(per), name.replace(" ", "_")))
    kinds = {kind_of(n) for _, n, _ in rows}
    print("INV-KINDS rows=%d kinds=%s" % (len(rows), ",".join(sorted(kinds))))
    for c in cpus:
        if c not in header:
            print("INV-MISSING cpu=%d reason=no_column_in_header" % c)
            continue
        short = [lb for lb, _, per in rows if c not in per]
        if short:
            print("INV-MISSING cpu=%d reason=no_count_in_%s" % (c, "+".join(short)))
    return 0


def pct(sorted_vals, p):
    idx = min(len(sorted_vals) - 1, max(0, int(round(p / 100.0 * len(sorted_vals) + 0.5)) - 1))
    return sorted_vals[idx]


def pair_run(a, b, rounds, timeout):
    """Run one ordered pair; return a dict of results."""
    p1r, p1w = os.pipe()
    p2r, p2w = os.pipe()
    pid = os.fork()
    if pid == 0:
        try:
            os.sched_setaffinity(0, {b})
            for _ in range(rounds + 1):
                os.read(p1r, 1)
                os.write(p2w, b"x")
        finally:
            os._exit(0)
    res = {"a": a, "b": b, "rounds": rounds, "status": "ok"}
    lat = []
    old = signal.signal(signal.SIGALRM, lambda *_: (_ for _ in ()).throw(Timeout()))
    signal.alarm(max(1, int(timeout)))
    try:
        os.sched_setaffinity(0, {a})
        os.write(p1w, b"x")  # warm-up: both sides are on their CPUs
        os.read(p2r, 1)
        time.sleep(0.05)
        before = totals([a, b])
        for _ in range(rounds):
            t0 = time.perf_counter_ns()
            os.write(p1w, b"x")
            os.read(p2r, 1)
            lat.append(time.perf_counter_ns() - t0)
        after = totals([a, b])
        res["sleeper"] = delta(before, after, b)
        res["waker"] = delta(before, after, a)
    except Timeout:
        res["status"] = "timeout"
    except OSError as exc:
        res["status"] = "error:%s" % exc.strerror
    finally:
        signal.alarm(0)
        signal.signal(signal.SIGALRM, old)
        try:
            os.kill(pid, signal.SIGKILL)
        except OSError:
            pass
        os.waitpid(pid, 0)
        for fd in (p1r, p1w, p2r, p2w):
            os.close(fd)
        try:
            os.sched_setaffinity(0, ORIG_AFFINITY)
        except OSError:
            pass
    if lat:
        lat.sort()
        res["lat"] = (lat[0] / 1000.0, lat[len(lat) // 2] / 1000.0, pct(lat, 99) / 1000.0, lat[-1] / 1000.0)
    return res


def cmd_pingpong(args):
    cpus = parse_cpus(args.cpus)
    deadline = time.monotonic() + args.timeout
    meds = []
    ok = 0
    for a in cpus:
        for b in cpus:
            if a == b:
                continue
            left = deadline - time.monotonic()
            if left <= 0:
                print("PP a=%d b=%d rounds=%d status=not_run" % (a, b, args.rounds))
                continue
            r = pair_run(a, b, args.rounds, left)
            line = "PP a=%d b=%d rounds=%d status=%s" % (a, b, args.rounds, r["status"])
            if "sleeper" in r:
                s = r["sleeper"]
                line += " sleeper_%s waker_resched=%d waker_func=%d wake_total=%d" % (
                    fmt_delta(s).replace(" ", " sleeper_"), r["waker"]["resched"],
                    r["waker"]["func"], s["resched"] + s["func"])
            if "lat" in r:
                mn, med, p99, mx = r["lat"]
                line += " min_us=%.1f median_us=%.1f p99_us=%.1f max_us=%.1f" % (mn, med, p99, mx)
                meds.append(med)
            print(line)
            sys.stdout.flush()
            if r["status"] == "ok":
                ok += 1
    if meds:
        meds.sort()
        print("PP-SUMMARY pairs_ok=%d median_us=%.1f min_us=%.1f max_us=%.1f"
              % (ok, meds[len(meds) // 2], meds[0], meds[-1]))
    return 0


def membarrier_call(libc, nr, cmd):
    return libc.syscall(nr, cmd, 0, 0)


def spin(cpu, stop, ready, errs):
    try:
        os.sched_setaffinity(0, {cpu})
        libc = ctypes.CDLL(None, use_errno=True)
        size = 1 << 22
        buf = ctypes.create_string_buffer(size)
        ready.append(cpu)
        # memset runs in C with the GIL released, so the thread stays on its
        # CPU as the running task of this mm
        while not stop.is_set():
            libc.memset(buf, 0, size)
    except OSError as exc:
        errs.append((cpu, str(exc)))


def cmd_membarrier(args):
    cpus = parse_cpus(args.cpus)
    nr = SYSCALL_MEMBARRIER.get(os.uname().machine)
    if nr is None:
        print("MB-UNSUPPORTED reason=no_syscall_number_for_%s" % os.uname().machine)
        return 3
    libc = ctypes.CDLL(None, use_errno=True)
    caps = membarrier_call(libc, nr, 0)
    err = ctypes.get_errno()
    need = MEMBARRIER_CMD_PRIVATE_EXPEDITED | MEMBARRIER_CMD_REGISTER_PRIVATE_EXPEDITED
    if caps < 0 or (caps & need) != need:
        print("MB-UNSUPPORTED reason=membarrier_query_%s errno=%d"
              % ("failed" if caps < 0 else "lacks_private_expedited_0x%x" % caps, err))
        return 3
    if membarrier_call(libc, nr, MEMBARRIER_CMD_REGISTER_PRIVATE_EXPEDITED) != 0:
        print("MB-REGISTER-FAILED errno=%d" % ctypes.get_errno())
        return 2
    print("MB-CAPS mask=0x%x" % caps)
    issuers = [cpus[0], cpus[1]]
    deadline = time.monotonic() + args.timeout
    for phase, issuer in enumerate(issuers, 1):
        targets = [c for c in cpus if c != issuer] if phase == 1 else [cpus[0]]
        stop = threading.Event()
        ready, errs = [], []
        threads = [threading.Thread(target=spin, args=(c, stop, ready, errs)) for c in targets]
        for t in threads:
            t.start()
        t_end = time.monotonic() + 10
        while len(ready) + len(errs) < len(targets) and time.monotonic() < t_end:
            time.sleep(0.01)
        status = "ok"
        if errs or len(ready) != len(targets):
            status = "pin_failed:%s" % (errs[0] if errs else "timeout")
        else:
            try:
                os.sched_setaffinity(0, {issuer})
                time.sleep(0.2)
                before = totals(targets)
                done = 0
                for _ in range(args.calls):
                    if time.monotonic() > deadline:
                        status = "timeout"
                        break
                    if membarrier_call(libc, nr, MEMBARRIER_CMD_PRIVATE_EXPEDITED) != 0:
                        status = "call_failed_errno_%d" % ctypes.get_errno()
                        break
                    done += 1
                after = totals(targets)
            except OSError as exc:
                status = "error:%s" % exc.strerror
                done = 0
        stop.set()
        for t in threads:
            t.join()
        try:
            os.sched_setaffinity(0, ORIG_AFFINITY)
        except OSError:
            pass
        if status != "ok":
            print("MB phase=%d issuer=%d calls=%d status=%s" % (phase, issuer, args.calls, status))
            continue
        for c in targets:
            d = delta(before, after, c)
            print("MB phase=%d issuer=%d cpu=%d calls=%d done=%d status=ok %s"
                  % (phase, issuer, c, args.calls, done, fmt_delta(d)))
    return 0


def main():
    global ORIG_AFFINITY
    ORIG_AFFINITY = os.sched_getaffinity(0)
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = ap.add_subparsers(dest="cmd", required=True)
    for name in ("inventory", "pingpong", "membarrier"):
        sp = sub.add_parser(name)
        sp.add_argument("--cpus", required=True)
        sp.add_argument("--timeout", type=int, default=300)
        if name == "pingpong":
            sp.add_argument("--rounds", type=int, default=1000)
        if name == "membarrier":
            sp.add_argument("--calls", type=int, default=1000)
    args = ap.parse_args()
    try:
        if args.cmd != "inventory" and len(parse_cpus(args.cpus)) < 2:
            print("need at least two CPUs", file=sys.stderr)
            return 2
        return {"inventory": cmd_inventory, "pingpong": cmd_pingpong,
                "membarrier": cmd_membarrier}[args.cmd](args)
    except (OSError, ValueError) as exc:
        print("%s: %s" % (args.cmd, exc), file=sys.stderr)
        return 2


ORIG_AFFINITY = set()
# IPI_PROC_INTERRUPTS lets host fixtures point the parser at a captured file.
PROC_INTERRUPTS = os.environ.get("IPI_PROC_INTERRUPTS", "/proc/interrupts")

if __name__ == "__main__":
    sys.exit(main())
