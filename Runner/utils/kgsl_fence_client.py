#!/usr/bin/env python3
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause-Clear
"""ctypes client for the KGSL draw-context, GPU-command and fence UAPI.

Ioctl numbers and structure layouts follow include/uapi/linux/msm_kgsl.h of
qualcomm-linux/kgsl (revision 9ae39989, kgsl-dlkm 2.0.4 of meta-qcom). The
layouts are the 64-bit ones, so a 32-bit python skips. The client prints one
"CASE <name> <PASS|FAIL|SKIP> <detail>" line per sub-case, "INFO" lines for
evidence, "KPI" lines for measurements and a final "SUMMARY" line.
"""

import argparse
import ctypes
import errno
import fcntl
import mmap
import os
import select
import signal
import sys
import time
import traceback

CLIENT_VERSION = "1"
DEVICE = "/dev/kgsl-3d0"
SYSFS_PROC = "/sys/class/kgsl/kgsl/proc"
MIN_DRV_MAJOR = 3
KGSL_IOC_TYPE = 0x09

# context flags
CTX_NO_GMEM_ALLOC = 0x2
CTX_PREAMBLE = 0x10
CTX_PER_CONTEXT_TS = 0x40
CTX_USER_TS = 0x80
CTX_PRIORITY_SHIFT = 12
CTX_PRIORITY_MASK = 0xF000
CTX_SECURE = 0x20000
CTX_LPAC = 0x20000000
CTX_TYPE_GL = 1 << 20
# adreno_drawctxt_create() rejects a context without PREAMBLE and
# NO_GMEM_ALLOC with EINVAL ("legacy context switch not supported").
CTX_DEFAULT = CTX_PREAMBLE | CTX_NO_GMEM_ALLOC | CTX_PER_CONTEXT_TS | CTX_TYPE_GL
# kgsl_add_event() refuses (EINVAL) an event on a timestamp newer than the
# context's QUEUED timestamp unless the context was created with
# KGSL_CONTEXT_USER_GENERATED_TS (kgsl_events.c). The fence cases that need a
# fence on a not yet submitted timestamp use such a context and pass each
# timestamp in kgsl_gpu_command, which get_timestamp() in the dispatcher
# requires to be newer than the last one issued (else ERANGE).
CTX_FENCE_FUTURE = CTX_DEFAULT | CTX_USER_TS
# command batch and list flags
CMDBATCH_SUBMIT_IB_LIST = 0x4
CMDLIST_IB = 0x1
OBJLIST_MEMOBJ = 0x8
# properties and timestamp types
PROP_DEVICE_INFO = 0x1
PROP_VERSION = 0x8
TS_CONSUMED = 1
TS_RETIRED = 2
TS_QUEUED = 3
TIMESTAMP_EVENT_FENCE = 2
# PM4 type-7 opcodes
CP_NOP = 0x10
CP_MEM_WRITE = 0x3D
# chip_id bits 31:24 (ADRENO_CHIPID_CORE) to the GPU family, from the
# adreno-gpulist.h core tables: 0x06/0x07 are a6xx cores (a6xx, a702, a704),
# 0x43 are gen7 (a7xx) and 0x44 are gen8 (a8xx) cores. All use PM4 type-7.
CHIP_CORE_FAMILY = {0x06: 6, 0x07: 6, 0x43: 7, 0x44: 8}
# Valid errnos for a context create past the per-process or memstore limit
# (kgsl_context_init(): KGSL_MAX_CONTEXTS_PER_PROC and KGSL_MEMSTORE_MAX).
LIMIT_ERRNOS = (errno.ENOSPC, errno.EBUSY, errno.EAGAIN, errno.ENOMEM)


class Skip(Exception):
    """A prerequisite of one sub-case is proven absent."""


class Fail(Exception):
    """A sub-case assertion failed."""


class GetProp(ctypes.Structure):
    _fields_ = [("type", ctypes.c_uint), ("value", ctypes.c_void_p),
                ("sizebytes", ctypes.c_size_t)]


class DevInfo(ctypes.Structure):
    _fields_ = [("device_id", ctypes.c_uint), ("chip_id", ctypes.c_uint),
                ("mmu_enabled", ctypes.c_uint),
                ("gmem_gpubaseaddr", ctypes.c_ulong),
                ("gpu_id", ctypes.c_uint), ("gmem_sizebytes", ctypes.c_size_t)]


class Version(ctypes.Structure):
    _fields_ = [("drv_major", ctypes.c_uint), ("drv_minor", ctypes.c_uint),
                ("dev_major", ctypes.c_uint), ("dev_minor", ctypes.c_uint)]


class CtxCreate(ctypes.Structure):
    _fields_ = [("flags", ctypes.c_uint), ("drawctxt_id", ctypes.c_uint)]


class CtxDestroy(ctypes.Structure):
    _fields_ = [("drawctxt_id", ctypes.c_uint)]


class WaitTs(ctypes.Structure):
    _fields_ = [("context_id", ctypes.c_uint), ("timestamp", ctypes.c_uint),
                ("timeout", ctypes.c_uint)]


class ReadTs(ctypes.Structure):
    _fields_ = [("context_id", ctypes.c_uint), ("type", ctypes.c_uint),
                ("timestamp", ctypes.c_uint)]


class TsEvent(ctypes.Structure):
    _fields_ = [("type", ctypes.c_int), ("timestamp", ctypes.c_uint),
                ("context_id", ctypes.c_uint), ("priv", ctypes.c_void_p),
                ("len", ctypes.c_size_t)]


class GpuobjAlloc(ctypes.Structure):
    _fields_ = [("size", ctypes.c_uint64), ("flags", ctypes.c_uint64),
                ("va_len", ctypes.c_uint64), ("mmapsize", ctypes.c_uint64),
                ("id", ctypes.c_uint), ("metadata_len", ctypes.c_uint),
                ("metadata", ctypes.c_uint64)]


class GpuobjFree(ctypes.Structure):
    _fields_ = [("flags", ctypes.c_uint64), ("priv", ctypes.c_uint64),
                ("id", ctypes.c_uint), ("type", ctypes.c_uint),
                ("len", ctypes.c_uint)]


class GpuobjInfo(ctypes.Structure):
    _fields_ = [("gpuaddr", ctypes.c_uint64), ("flags", ctypes.c_uint64),
                ("size", ctypes.c_uint64), ("va_len", ctypes.c_uint64),
                ("va_addr", ctypes.c_uint64), ("id", ctypes.c_uint)]


class CmdObject(ctypes.Structure):
    _fields_ = [("offset", ctypes.c_uint64), ("gpuaddr", ctypes.c_uint64),
                ("size", ctypes.c_uint64), ("flags", ctypes.c_uint),
                ("id", ctypes.c_uint)]


class GpuCommand(ctypes.Structure):
    _fields_ = [("flags", ctypes.c_uint64), ("cmdlist", ctypes.c_uint64),
                ("cmdsize", ctypes.c_uint), ("numcmds", ctypes.c_uint),
                ("objlist", ctypes.c_uint64), ("objsize", ctypes.c_uint),
                ("numobjs", ctypes.c_uint), ("synclist", ctypes.c_uint64),
                ("syncsize", ctypes.c_uint), ("numsyncs", ctypes.c_uint),
                ("context_id", ctypes.c_uint), ("timestamp", ctypes.c_uint)]


class SyncMerge(ctypes.Structure):
    _fields_ = [("name", ctypes.c_char * 32), ("fd2", ctypes.c_int32),
                ("fence", ctypes.c_int32), ("flags", ctypes.c_uint32),
                ("pad", ctypes.c_uint32)]


class SyncFileInfo(ctypes.Structure):
    """struct sync_file_info of linux/sync_file.h (56 bytes)."""
    _fields_ = [("name", ctypes.c_char * 32), ("status", ctypes.c_int32),
                ("flags", ctypes.c_uint32), ("num_fences", ctypes.c_uint32),
                ("pad", ctypes.c_uint32), ("sync_fence_info", ctypes.c_uint64)]


def _ioc(direction, ioc_type, nr, size):
    return (direction << 30) | (size << 16) | (ioc_type << 8) | nr


def _kgsl(direction, nr, struct):
    return _ioc(direction, KGSL_IOC_TYPE, nr, ctypes.sizeof(struct))


IOCTL_GETPROPERTY = _kgsl(3, 0x2, GetProp)
IOCTL_WAITTS_CTXTID = _kgsl(1, 0x7, WaitTs)
IOCTL_DRAWCTXT_CREATE = _kgsl(3, 0x13, CtxCreate)
IOCTL_DRAWCTXT_DESTROY = _kgsl(1, 0x14, CtxDestroy)
IOCTL_READTS_CTXTID = _kgsl(3, 0x16, ReadTs)
IOCTL_TIMESTAMP_EVENT = _kgsl(3, 0x33, TsEvent)
IOCTL_GPUOBJ_ALLOC = _kgsl(3, 0x45, GpuobjAlloc)
IOCTL_GPUOBJ_FREE = _kgsl(1, 0x46, GpuobjFree)
IOCTL_GPUOBJ_INFO = _kgsl(3, 0x47, GpuobjInfo)
IOCTL_GPU_COMMAND = _kgsl(3, 0x4A, GpuCommand)
SYNC_IOC_MERGE = _ioc(3, 0x3E, 3, ctypes.sizeof(SyncMerge))
SYNC_IOC_FILE_INFO = _ioc(3, 0x3E, 4, ctypes.sizeof(SyncFileInfo))


def errname(code):
    return errno.errorcode.get(code, str(code))


def pm4_parity(value):
    return 1 if bin(value).count("1") % 2 == 0 else 0


def pkt7(opcode, count):
    return ((7 << 28) | (pm4_parity(count) << 15) | ((opcode & 0x7F) << 16) |
            (pm4_parity(opcode & 0x7F) << 23) | count)


def words(values):
    out = bytearray()
    for val in values:
        out += (val & 0xFFFFFFFF).to_bytes(4, "little")
    return bytes(out)


def emit(kind, text):
    sys.stdout.write("%s %s\n" % (kind, text))
    sys.stdout.flush()


def now_ns():
    return time.monotonic_ns()


class Mem:
    """One GPU object with its CPU mapping."""

    def __init__(self, dev, size):
        alloc = GpuobjAlloc(size=size)
        dev.ioctl(IOCTL_GPUOBJ_ALLOC, alloc)
        self.dev = dev
        self.id = alloc.id
        self.size = size
        self.mapped = None
        info = GpuobjInfo(id=self.id)
        try:
            dev.ioctl(IOCTL_GPUOBJ_INFO, info)
            self.gpuaddr = info.gpuaddr
            self.mapped = mmap.mmap(dev.fd, int(alloc.mmapsize), mmap.MAP_SHARED,
                                    mmap.PROT_READ | mmap.PROT_WRITE,
                                    offset=self.id * mmap.PAGESIZE)
        except Exception:
            self.free()
            raise

    def free(self):
        if self.mapped is not None:
            self.mapped.close()
            self.mapped = None
        if self.id:
            req = GpuobjFree(id=self.id)
            self.dev.ioctl(IOCTL_GPUOBJ_FREE, req)
            self.id = 0

    def write(self, offset, data):
        self.mapped[offset:offset + len(data)] = data

    def read32(self, offset):
        return int.from_bytes(self.mapped[offset:offset + 4], "little")


class Dev:
    """One open file descriptor on the KGSL device node."""

    def __init__(self):
        self.fd = os.open(DEVICE, os.O_RDWR | getattr(os, "O_CLOEXEC", 0))

    def close(self):
        if self.fd >= 0:
            os.close(self.fd)
            self.fd = -1

    def ioctl(self, req, obj):
        return fcntl.ioctl(self.fd, req, obj, True)

    def getprop(self, ptype, obj):
        prop = GetProp(type=ptype, value=ctypes.addressof(obj),
                       sizebytes=ctypes.sizeof(obj))
        self.ioctl(IOCTL_GETPROPERTY, prop)
        return obj

    def ctx_create(self, flags=CTX_DEFAULT):
        req = CtxCreate(flags=flags)
        self.ioctl(IOCTL_DRAWCTXT_CREATE, req)
        return req.drawctxt_id

    def ctx_destroy(self, ctx):
        self.ioctl(IOCTL_DRAWCTXT_DESTROY, CtxDestroy(drawctxt_id=ctx))

    def readts(self, ctx, kind):
        req = ReadTs(context_id=ctx, type=kind)
        self.ioctl(IOCTL_READTS_CTXTID, req)
        return req.timestamp

    def wait(self, ctx, stamp, timeout_ms):
        self.ioctl(IOCTL_WAITTS_CTXTID,
                   WaitTs(context_id=ctx, timestamp=stamp, timeout=timeout_ms))

    def submit(self, ctx, ib, ib_dwords, objs, stamp=0):
        cmd = CmdObject(gpuaddr=ib.gpuaddr, size=ib_dwords * 4, flags=CMDLIST_IB,
                        id=ib.id)
        olist = (CmdObject * len(objs))()
        for idx, mem in enumerate(objs):
            olist[idx] = CmdObject(gpuaddr=mem.gpuaddr, size=mem.size,
                                   flags=OBJLIST_MEMOBJ, id=mem.id)
        req = GpuCommand(flags=CMDBATCH_SUBMIT_IB_LIST,
                         cmdlist=ctypes.addressof(cmd),
                         cmdsize=ctypes.sizeof(CmdObject), numcmds=1,
                         objlist=ctypes.addressof(olist),
                         objsize=ctypes.sizeof(CmdObject), numobjs=len(objs),
                         context_id=ctx, timestamp=stamp)
        self.ioctl(IOCTL_GPU_COMMAND, req)
        return req.timestamp

    def fence(self, ctx, stamp, length=4):
        blob = ctypes.c_int(-1)
        req = TsEvent(type=TIMESTAMP_EVENT_FENCE, timestamp=stamp,
                      context_id=ctx, priv=ctypes.addressof(blob), len=length)
        self.ioctl(IOCTL_TIMESTAMP_EVENT, req)
        return blob.value


def fence_status(fd):
    """dma_fence status of a sync_file (SYNC_IOC_FILE_INFO with no fence
    array): 1 signaled, 0 active, negative errno when signaled with an error;
    None when the ioctl is refused."""
    info = SyncFileInfo()
    try:
        fcntl.ioctl(fd, SYNC_IOC_FILE_INFO, info, True)
    except OSError as exc:
        emit("INFO", "SYNC_IOC_FILE_INFO on fd %d refused errno=%d (%s), fence error status unknown" % (
            fd, exc.errno, errname(exc.errno)))
        return None
    return info.status


def fence_state(fd, timeout_s):
    """Return (signaled, error) of a sync_file fd, waiting up to timeout_s.

    sync_file_poll() reports only EPOLLIN, with or without a fence error, so
    the error is the negative dma_fence status read with SYNC_IOC_FILE_INFO
    (0 when signaled without error or the status is unknown)."""
    poller = select.poll()
    poller.register(fd, select.POLLIN)
    events = poller.poll(int(timeout_s * 1000))
    if not events:
        return False, 0
    status = fence_status(fd)
    return True, status if status is not None and status < 0 else 0


def fence_signaled_now(fd):
    return fence_state(fd, 0)[0]


def fd_count():
    return len(os.listdir("/proc/self/fd"))


def proc_snapshot():
    """Integer counters of this process below the KGSL sysfs proc directory."""
    base = os.path.join(SYSFS_PROC, str(os.getpid()))
    snap = {}
    if not os.path.isdir(base):
        return snap
    for name in sorted(os.listdir(base)):
        path = os.path.join(base, name)
        if not os.path.isfile(path) or "max" in name or "peak" in name:
            continue
        try:
            with open(path) as handle:
                snap[name] = int(handle.read().split()[0])
        except (OSError, ValueError, IndexError):
            continue
    return snap


def counters_grown(before, after):
    return ["%s %d->%d" % (key, before.get(key, 0), val)
            for key, val in sorted(after.items()) if val > before.get(key, 0)]


class Env:
    def __init__(self, args):
        self.args = args
        self.chip_id = 0
        self.gen = 0
        self.family = 0
        self.version = (0, 0, 0, 0)
        self.counts = {"PASS": 0, "FAIL": 0, "SKIP": 0}

    def probe(self):
        """Open the device and read identity. Raises Skip when unusable."""
        if ctypes.sizeof(ctypes.c_void_p) != 8:
            raise Skip("client layouts are 64-bit only, python is 32-bit")
        if not os.path.exists(DEVICE):
            raise Skip("%s absent (the runner checks whether msm_kgsl is shipped before it starts the client)" % DEVICE)
        try:
            dev = Dev()
        except OSError as exc:
            # A node that exists but does not open is a shipped but unusable
            # device; only a permission refusal for a non-root user is SKIP.
            if exc.errno in (errno.EACCES, errno.EPERM) and os.geteuid() != 0:
                raise Skip("cannot open %s as uid %d: %s (run as root)" % (
                    DEVICE, os.geteuid(), errname(exc.errno)))
            raise Fail("cannot open %s: %s" % (DEVICE, errname(exc.errno)))
        try:
            ver = dev.getprop(PROP_VERSION, Version())
            info = dev.getprop(PROP_DEVICE_INFO, DevInfo())
        except OSError as exc:
            raise Fail("GETPROPERTY failed: %s" % errname(exc.errno))
        finally:
            dev.close()
        self.version = (ver.drv_major, ver.drv_minor, ver.dev_major, ver.dev_minor)
        self.chip_id = info.chip_id
        self.gen = (info.chip_id >> 24) & 0xFF
        self.family = CHIP_CORE_FAMILY.get(self.gen, 0)
        emit("INFO", "kgsl uapi=%d.%d dev=%d.%d chip_id=0x%08x core=0x%02x family=a%sxx gpu_id=%d client=%s" % (
            ver.drv_major, ver.drv_minor, ver.dev_major, ver.dev_minor,
            info.chip_id, self.gen, self.family or "?", info.gpu_id, CLIENT_VERSION))
        if ver.drv_major < MIN_DRV_MAJOR:
            raise Skip("KGSL UAPI %d.%d older than the client layouts (>= %d.x)" % (
                ver.drv_major, ver.drv_minor, MIN_DRV_MAJOR))

    def need_submit(self):
        if not self.family:
            raise Skip("chip_id 0x%08x core 0x%02x is not an a6xx/a7xx/a8xx core with a known "
                       "PM4 type-7 encoding (cores 0x06, 0x07, 0x43, 0x44)" % (self.chip_id, self.gen))

    def case(self, name, func, *fargs):
        fds = fd_count()
        # The per-process sysfs directory exists only while the process holds
        # an open KGSL fd, so a sentinel fd stays open across the whole case.
        try:
            sentinel = Dev()
        except OSError:
            sentinel = None
        before = proc_snapshot()
        status, detail = "PASS", ""
        try:
            detail = func(*fargs) or ""
        except Skip as exc:
            status, detail = "SKIP", str(exc)
        except Fail as exc:
            status, detail = "FAIL", str(exc)
        except OSError as exc:
            status, detail = "FAIL", "unexpected %s (%s)" % (errname(exc.errno), exc)
        except Exception:
            status = "FAIL"
            detail = "client exception: " + traceback.format_exc().strip().splitlines()[-1]
        grown = []
        deadline = time.monotonic() + 3.0
        while True:
            grown = counters_grown(before, proc_snapshot())
            if not grown or time.monotonic() >= deadline:
                break
            time.sleep(0.1)
        final = proc_snapshot()
        if sentinel is not None:
            sentinel.close()
        after_fds = fd_count()
        if sentinel is None:
            emit("INFO", "%s: sentinel open failed, per-process counters not comparable" % name)
        elif not final:
            emit("WARN", "%s: %s/%d absent with the sentinel fd open, counter guard blind" % (
                name, SYSFS_PROC, os.getpid()))
        else:
            emit("INFO", "%s counters before=%s after=%s" % (
                name, ",".join("%s=%d" % kv for kv in sorted(before.items())) or "none",
                ",".join("%s=%d" % kv for kv in sorted(final.items())) or "none"))
        if status == "PASS" and (grown or after_fds != fds):
            status = "FAIL"
            detail = "leak after %s: fd %d->%d, per-process counters grown: %s" % (
                detail, fds, after_fds, ", ".join(grown) or "none")
        elif status != "SKIP":
            detail = "%s [fd %d->%d, counters %s]" % (
                detail, fds, after_fds, "back to baseline" if not grown else "grown " + ",".join(grown))
        self.counts[status] += 1
        emit("CASE", "%s %s %s" % (name, status, detail))
        return status


def expect_errno(want, func, what):
    """Run func, require OSError with errno in want."""
    try:
        func()
    except OSError as exc:
        if exc.errno in want:
            return errname(exc.errno)
        raise Fail("%s failed with %s, expected %s" % (
            what, errname(exc.errno), "/".join(errname(e) for e in want)))
    raise Fail("%s succeeded, expected %s" % (what, "/".join(errname(e) for e in want)))


# ---------------------------------------------------------------- ctx cases
def case_create_destroy():
    dev = Dev()
    try:
        ctx = dev.ctx_create()
        if ctx == 0:
            raise Fail("create returned context id 0")
        dev.ctx_destroy(ctx)
        err = expect_errno((errno.EINVAL,), lambda: dev.readts(ctx, TS_RETIRED),
                           "readtimestamp on destroyed context %d" % ctx)
        return "ctx %d created and destroyed, later use -> %s" % (ctx, err)
    finally:
        dev.close()


def case_destroy_invalid():
    dev = Dev()
    try:
        ctx = dev.ctx_create()
        dev.ctx_destroy(ctx)
        out = []
        for bad in (0, 0xFFFFFFFF, ctx + 100000):
            out.append("%d->%s" % (bad, expect_errno(
                (errno.EINVAL,), lambda b=bad: dev.ctx_destroy(b),
                "destroy of invalid id %d" % bad)))
        return " ".join(out)
    finally:
        dev.close()


def case_double_destroy():
    dev = Dev()
    try:
        ctx = dev.ctx_create()
        dev.ctx_destroy(ctx)
        err = expect_errno((errno.EINVAL,), lambda: dev.ctx_destroy(ctx),
                           "second destroy of ctx %d" % ctx)
        return "ctx %d second destroy -> %s" % (ctx, err)
    finally:
        dev.close()


def case_destroy_foreign():
    owner, other = Dev(), Dev()
    try:
        ctx = owner.ctx_create()
        err = expect_errno((errno.EINVAL,), lambda: other.ctx_destroy(ctx),
                           "destroy of ctx %d through a second fd" % ctx)
        owner.ctx_destroy(ctx)
        return "ctx %d owned by fd A, destroy via fd B -> %s, owner destroy ok" % (ctx, err)
    finally:
        owner.close()
        other.close()


def case_priorities():
    dev = Dev()
    made = []
    try:
        for prio in range(16):
            ctx = dev.ctx_create(CTX_DEFAULT |
                                 ((prio << CTX_PRIORITY_SHIFT) & CTX_PRIORITY_MASK))
            made.append(ctx)
            dev.readts(ctx, TS_RETIRED)
        ids = ",".join(str(c) for c in made)
        if len(set(made)) != len(made):
            raise Fail("duplicate context ids for 16 priorities: %s" % ids)
        return "16 priority levels created with unique ids %s" % ids
    finally:
        for ctx in made:
            dev.ctx_destroy(ctx)
        dev.close()


def case_flags_all():
    dev = Dev()
    flags = 0xFFFFFFFF & ~CTX_SECURE & ~CTX_LPAC
    try:
        try:
            ctx = dev.ctx_create(flags)
        except OSError as exc:
            if exc.errno in (errno.EINVAL, errno.EPERM, errno.EOPNOTSUPP, errno.ENODEV):
                return "flags 0x%08x branch=rejected with %s" % (flags, errname(exc.errno))
            raise Fail("flags 0x%08x failed with %s, expected success, EINVAL, EPERM or EOPNOTSUPP" % (
                flags, errname(exc.errno)))
        queued = dev.readts(ctx, TS_QUEUED)
        retired = dev.readts(ctx, TS_RETIRED)
        dev.ctx_destroy(ctx)
        # adreno_drawctxt_create() masks the flags to the supported set, so a
        # plain create must still succeed afterwards.
        again = dev.ctx_create()
        dev.ctx_destroy(again)
        return ("flags 0x%08x branch=accepted, ctx %d queued=%d retired=%d, destroyed, "
                "plain create %d ok" % (flags, ctx, queued, retired, again))
    finally:
        dev.close()


def drain_to_max(dev, cap):
    made = []
    err = None
    for _ in range(cap):
        try:
            made.append(dev.ctx_create())
        except OSError as exc:
            err = exc.errno
            break
    return made, err


def check_limit(made, err, cap, label):
    """Return the context limit drain_to_max() reached, or raise Fail."""
    if err is None:
        raise Fail("%s: created %d contexts without reaching a limit (cap --max-contexts %d)" % (
            label, len(made), cap))
    if err not in LIMIT_ERRNOS:
        raise Fail("%s: create after %d contexts failed with %s, expected ENOSPC or EBUSY" % (
            label, len(made), errname(err)))
    if not made:
        raise Fail("%s: the first context create failed with %s, no context limit was measured" % (
            label, errname(err)))
    return len(made)


# kgsl_context_init() counts a context against the per-process limit until
# kgsl_context_destroy() runs on its last kref put, which can come after
# IOCTL_KGSL_DRAWCTXT_DESTROY or the fd close returns (a pending event or
# fence callback still holds a reference; the kernel list shows such contexts
# as "detached"). A lower count right after a destroy is therefore re-measured
# for up to LIMIT_SETTLE_S before it is called a leak, and a higher count than
# the reference only means the reference was taken while a release was pending.
LIMIT_SETTLE_S = 2.0
LIMIT_SETTLE_STEP_S = 0.1


def settled_limit(dev_open, cap, label, want):
    """Measure the context limit until it reaches want or LIMIT_SETTLE_S ends.

    dev_open() returns (dev, close_after); the contexts of every attempt are
    destroyed (or the fd closed) before the next one. Return (limit, attempts).
    """
    end = time.monotonic() + LIMIT_SETTLE_S
    attempts = 0
    while True:
        attempts += 1
        dev, close_after = dev_open()
        made, err = drain_to_max(dev, cap)
        try:
            got = check_limit(made, err, cap, label)
        finally:
            if close_after:
                dev.close()
            else:
                for ctx in made:
                    dev.ctx_destroy(ctx)
        if want is None or got >= want or time.monotonic() >= end:
            return got, attempts
        time.sleep(LIMIT_SETTLE_STEP_S)


def case_max_destroy(args):
    dev = Dev()
    made = []
    try:
        made, err = drain_to_max(dev, args.max_contexts)
        limit = check_limit(made, err, args.max_contexts, "drain")
        for ctx in made:
            dev.ctx_destroy(ctx)
        made = []
        again = dev.ctx_create()
        dev.ctx_destroy(again)
        return "limit %d then %s, destroyed all, create works again (ctx %d)" % (
            limit, errname(err), again)
    finally:
        for ctx in made:
            try:
                dev.ctx_destroy(ctx)
            except OSError:
                pass
        dev.close()


def case_max_close(args):
    first = None
    for rnd in range(2):
        limit, attempts = settled_limit(lambda: (Dev(), True), args.max_contexts,
                                        "round %d" % rnd, first)
        emit("INFO", "ctx_create_to_max_fd_close round %d: limit %d after %d measurement(s)" % (
            rnd, limit, attempts))
        if first is None or limit > first:
            first = limit
        elif limit < first:
            raise Fail("context leak on close: limit %d in round 0, %d after fd close "
                       "(still lower after %.1f s of re-measuring)" % (first, limit, LIMIT_SETTLE_S))
    return "limit %d reproduced after closing the fd with all contexts live" % first


# -------------------------------------------------------------- submit cases
class Rig:
    """A device fd with a context, an IB buffer and a scratch buffer."""

    def __init__(self, env, flags=None, dev=None):
        env.need_submit()
        self.env = env
        self.owns_dev = dev is None
        self.dev = Dev() if dev is None else dev
        self.ctx = 0
        self.ib = self.scratch = None
        try:
            self.ctx = self.dev.ctx_create() if flags is None else self.dev.ctx_create(flags)
            self.ib = Mem(self.dev, mmap.PAGESIZE)
            self.scratch = Mem(self.dev, mmap.PAGESIZE)
        except Exception:
            self.close()
            raise

    def nop_ib(self, count=4):
        pkt = [pkt7(CP_NOP, count)] + [0] * count
        self.ib.write(0, words(pkt))
        return len(pkt)

    def write_ib(self, offset, value):
        addr = self.scratch.gpuaddr + offset
        pkt = [pkt7(CP_MEM_WRITE, 3), addr & 0xFFFFFFFF, addr >> 32, value]
        self.ib.write(0, words(pkt))
        return len(pkt)

    def submit(self, dwords, stamp=0):
        return self.dev.submit(self.ctx, self.ib, dwords, [self.ib, self.scratch], stamp)

    def close(self):
        for mem in (self.ib, self.scratch):
            if mem is not None:
                try:
                    mem.free()
                except OSError:
                    pass
        if self.ctx:
            try:
                self.dev.ctx_destroy(self.ctx)
            except OSError:
                pass
        if self.owns_dev:
            self.dev.close()


def ts_newer(a, b):
    return ((a - b) & 0xFFFFFFFF) < 0x80000000 and a != b


def case_nop_retire(env):
    rig = Rig(env)
    try:
        stamps = []
        for _ in range(8):
            stamps.append(rig.submit(rig.nop_ib()))
        for prev, cur in zip(stamps, stamps[1:]):
            if not ts_newer(cur, prev):
                raise Fail("timestamps not increasing: %s" % stamps)
        rig.dev.wait(rig.ctx, stamps[-1], env.args.timeout_ms)
        retired = rig.dev.readts(rig.ctx, TS_RETIRED)
        queued = rig.dev.readts(rig.ctx, TS_QUEUED)
        if ts_newer(stamps[-1], retired):
            raise Fail("timestamp %d not retired after wait, retired=%d" % (stamps[-1], retired))
        return "8 NOP IBs ts %s retired=%d queued=%d" % (
            ",".join(str(s) for s in stamps), retired, queued)
    finally:
        rig.close()


def case_mem_write(env):
    rig = Rig(env)
    try:
        values = [0xA5A50000 | idx for idx in range(4)]
        rig.scratch.write(0, words([0xDEADBEEF] * 4))
        last = 0
        for idx, val in enumerate(values):
            last = rig.submit(rig.write_ib(idx * 4, val))
            rig.dev.wait(rig.ctx, last, env.args.timeout_ms)
        got = [rig.scratch.read32(idx * 4) for idx in range(4)]
        if got != values:
            raise Fail("scratch readback %s expected %s" % (
                ["0x%08x" % g for g in got], ["0x%08x" % v for v in values]))
        return "4 CP_MEM_WRITE values read back: %s" % ",".join("0x%08x" % g for g in got)
    finally:
        rig.close()


def case_wait_timeout(env):
    rig = Rig(env)
    try:
        future = (rig.dev.readts(rig.ctx, TS_QUEUED) + 1000) & 0xFFFFFFFF
        start = now_ns()
        # adreno_drawctxt_wait() calls kgsl_add_event(), which returns -EINVAL
        # for a timestamp newer than QUEUED unless the context was created with
        # KGSL_CONTEXT_USER_GENERATED_TS (kgsl_events.c, timestamp_cmp check).
        # The client context does not set that flag, so EINVAL is immediate.
        err = expect_errno((errno.EINVAL,),
                           lambda: rig.dev.wait(rig.ctx, future, 200),
                           "wait on never-submitted timestamp %d" % future)
        took = (now_ns() - start) / 1e6
        if took > 5000:
            raise Fail("rejected wait on future ts %d took %.0f ms" % (future, took))
        # The context must still work after the rejection.
        stamp = rig.submit(rig.nop_ib())
        rig.dev.wait(rig.ctx, stamp, env.args.timeout_ms)
        return "future ts %d wait -> %s after %.0f ms, ctx still retires ts %d" % (
            future, err, took, stamp)
    finally:
        rig.close()


def case_submit_invalid(env):
    rig = Rig(env)
    try:
        out = []
        dwords = rig.nop_ib()
        bad_ctx = rig.ctx + 100000
        out.append("bad ctx->" + expect_errno(
            (errno.EINVAL,), lambda: rig.dev.submit(bad_ctx, rig.ib, dwords, [rig.ib]),
            "submit on invalid context"))
        other = Dev()
        try:
            out.append("foreign ctx->" + expect_errno(
                (errno.EINVAL,), lambda: other.submit(rig.ctx, rig.ib, dwords, [rig.ib]),
                "submit on a context of another fd"))
        finally:
            other.close()
        stamp = rig.submit(dwords)
        rig.dev.wait(rig.ctx, stamp, env.args.timeout_ms)
        out.append("ctx still usable ts=%d" % stamp)
        return " ".join(out)
    finally:
        rig.close()


def case_destroy_busy(env):
    rig = Rig(env)
    try:
        stamps = [rig.submit(rig.nop_ib(64)) for _ in range(32)]
        ctx = rig.ctx
        rig.dev.ctx_destroy(ctx)
        rig.ctx = 0
        time.sleep(0.2)
        # A stuck or wedged GPU would not retire a fresh NOP on a new context.
        # Own IB buffer: the in-flight NOPs may still read rig.ib.
        probe = rig.dev.ctx_create()
        pmem = None
        try:
            pmem = Mem(rig.dev, mmap.PAGESIZE)
            pkt = [pkt7(CP_NOP, 4)] + [0] * 4
            pmem.write(0, words(pkt))
            stamp = rig.dev.submit(probe, pmem, len(pkt), [pmem])
            rig.dev.wait(probe, stamp, env.args.timeout_ms)
        finally:
            if pmem is not None:
                pmem.free()
            rig.dev.ctx_destroy(probe)
        return ("destroyed ctx %d with %d submissions in flight, last ts %d, "
                "new ctx %d retired ts %d within %d ms" % (
                    ctx, len(stamps), stamps[-1], probe, stamp, env.args.timeout_ms))
    finally:
        rig.close()


# --------------------------------------------------------------- fence cases
def case_fence_signals(env):
    rig = Rig(env)
    fd = -1
    try:
        stamp = rig.submit(rig.nop_ib())
        fd = rig.dev.fence(rig.ctx, stamp)
        if fd < 0:
            raise Fail("fence fd %d invalid" % fd)
        sig, err = fence_state(fd, env.args.timeout_ms / 1000.0)
        if not sig:
            raise Fail("fence for ts %d not signaled within %d ms" % (stamp, env.args.timeout_ms))
        if err:
            raise Fail("fence for ts %d signaled with error status %d (%s)" % (stamp, err, errname(-err)))
        retired = rig.dev.readts(rig.ctx, TS_RETIRED)
        if ts_newer(stamp, retired):
            raise Fail("fence signaled but ts %d not retired (retired=%d)" % (stamp, retired))
        return "fence fd %d for ts %d signaled, retired=%d" % (fd, stamp, retired)
    finally:
        if fd >= 0:
            os.close(fd)
        rig.close()


def case_fence_past(env):
    rig = Rig(env)
    fd = -1
    try:
        stamp = rig.submit(rig.nop_ib())
        rig.dev.wait(rig.ctx, stamp, env.args.timeout_ms)
        fd = rig.dev.fence(rig.ctx, stamp)
        if not fence_signaled_now(fd):
            raise Fail("fence for already retired ts %d is not signaled at creation" % stamp)
        return "fence on retired ts %d signaled immediately (kgsl_add_fence_event retired path)" % stamp
    finally:
        if fd >= 0:
            os.close(fd)
        rig.close()


def case_fence_future(env):
    rig = Rig(env, flags=CTX_FENCE_FUTURE)
    fd = -1
    try:
        queued = rig.dev.readts(rig.ctx, TS_QUEUED)
        future = (queued + 1) & 0xFFFFFFFF
        emit("INFO", "fence_future_timestamp ctx %d flags 0x%x (USER_GENERATED_TS) queued=%d fence ts %d" % (
            rig.ctx, CTX_FENCE_FUTURE, queued, future))
        fd = rig.dev.fence(rig.ctx, future)
        if fence_state(fd, 0.5)[0]:
            raise Fail("fence for future ts %d signaled before any submission" % future)
        stamp = rig.submit(rig.nop_ib(), future)
        if stamp != future:
            raise Fail("next submission got ts %d, expected the fenced ts %d" % (stamp, future))
        sig, err = fence_state(fd, env.args.timeout_ms / 1000.0)
        if not sig or err:
            raise Fail("fence for ts %d after submission: signaled=%s error=%s" % (future, sig, err))
        return "future ts %d unsignaled for 500 ms, signaled after submit" % future
    finally:
        if fd >= 0:
            os.close(fd)
        rig.close()


def case_fence_merge(env):
    rig = Rig(env, flags=CTX_FENCE_FUTURE)
    fds = []
    try:
        queued = rig.dev.readts(rig.ctx, TS_QUEUED)
        emit("INFO", "fence_merge ctx %d flags 0x%x (USER_GENERATED_TS) queued=%d fence ts %d and %d" % (
            rig.ctx, CTX_FENCE_FUTURE, queued, queued + 1, queued + 2))
        fd_a = rig.dev.fence(rig.ctx, (queued + 1) & 0xFFFFFFFF)
        fd_b = rig.dev.fence(rig.ctx, (queued + 2) & 0xFFFFFFFF)
        fds = [fd_a, fd_b]
        merge = SyncMerge(name=b"kgsl-merge", fd2=fd_b)
        try:
            fcntl.ioctl(fd_a, SYNC_IOC_MERGE, merge, True)
        except OSError as exc:
            raise Fail("SYNC_IOC_MERGE failed: %s" % errname(exc.errno))
        fds.append(merge.fence)
        rig.submit(rig.nop_ib(), (queued + 1) & 0xFFFFFFFF)
        if fence_state(merge.fence, 0.5)[0]:
            raise Fail("merged fence signaled after only the first of two timestamps")
        rig.submit(rig.nop_ib(), (queued + 2) & 0xFFFFFFFF)
        sig, err = fence_state(merge.fence, env.args.timeout_ms / 1000.0)
        if not sig or err:
            raise Fail("merged fence after both submissions: signaled=%s error=%s" % (sig, err))
        return "merge of ts %d and %d stayed unsignaled after the first, signaled after both" % (
            queued + 1, queued + 2)
    finally:
        for fd in fds:
            if fd >= 0:
                os.close(fd)
        rig.close()


def case_fence_invalid(env):
    dev = Dev()
    try:
        ctx = dev.ctx_create()
        # Fence the context's RETIRED timestamp: kgsl_add_fence_event() then
        # signals the fence at once without kgsl_add_event(), whose "newer
        # than QUEUED" EINVAL would otherwise answer every request below and
        # hide a missing length, lookup or ownership check (kgsl_sync.c).
        done = dev.readts(ctx, TS_RETIRED)
        out = ["retired ts=%d" % done]
        fd = dev.fence(ctx, done)
        try:
            sig, err = fence_state(fd, 1.0)
        finally:
            os.close(fd)
        if not sig:
            raise Fail("control: fence on the retired timestamp %d through the owner fd was not "
                       "signaled within 1 s" % done)
        out.append("control owner fd->signaled(status=%s)" % err)
        out.append("bad ctx->" + expect_errno(
            (errno.EINVAL,), lambda: dev.fence(ctx + 100000, done), "fence on invalid context"))
        out.append("bad len->" + expect_errno(
            (errno.EINVAL,), lambda: dev.fence(ctx, done, length=8), "fence with blob length 8"))
        other = Dev()
        try:
            out.append("foreign ctx->" + expect_errno(
                (errno.EINVAL,), lambda: other.fence(ctx, done), "fence on a context of another fd"))
        finally:
            other.close()
        req = TsEvent(type=0x7F, timestamp=done, context_id=ctx)
        out.append("bad type->" + expect_errno(
            (errno.EINVAL,), lambda: dev.ioctl(IOCTL_TIMESTAMP_EVENT, req), "event of unknown type"))
        dev.ctx_destroy(ctx)
        return " ".join(out)
    finally:
        dev.close()


def case_fence_cancel(env):
    dev = Dev()
    fd = -1
    try:
        ctx = dev.ctx_create(CTX_FENCE_FUTURE)
        future = (dev.readts(ctx, TS_QUEUED) + 5) & 0xFFFFFFFF
        emit("INFO", "fence_server_cancel_on_ctx_destroy ctx %d flags 0x%x (USER_GENERATED_TS) fence ts %d" % (
            ctx, CTX_FENCE_FUTURE, future))
        fd = dev.fence(ctx, future)
        if fence_state(fd, 0.3)[0]:
            raise Fail("fence for future ts %d signaled before the context was destroyed" % future)
        dev.ctx_destroy(ctx)
        sig, err = fence_state(fd, env.args.timeout_ms / 1000.0)
        if not sig:
            raise Fail("pending fence not signaled within %d ms after its context was destroyed" % (
                env.args.timeout_ms))
        return "pending fence on ts %d signaled after destroy (error status=%s), no hang" % (future, err)
    finally:
        if fd >= 0:
            os.close(fd)
        dev.close()


# ------------------------------------------------------- multi-client cases
def worker(env, idx, rounds, timeout_ms):
    """Child body: private fd and context, NOP submissions with fences."""
    try:
        rig = Rig(env)
    except Exception as exc:
        return "FAIL setup: %s" % exc
    try:
        for rnd in range(rounds):
            stamp = rig.submit(rig.nop_ib())
            fd = rig.dev.fence(rig.ctx, stamp)
            try:
                sig, err = fence_state(fd, timeout_ms / 1000.0)
            finally:
                os.close(fd)
            if not sig or err:
                return "FAIL round %d fence ts %d signaled=%s error=%s" % (rnd, stamp, sig, err)
            retired = rig.dev.readts(rig.ctx, TS_RETIRED)
            if ts_newer(stamp, retired):
                return "FAIL round %d ts %d not retired (%d)" % (rnd, stamp, retired)
        queued = rig.dev.readts(rig.ctx, TS_QUEUED)
        return "PASS ctx=%d rounds=%d queued=%d" % (rig.ctx, rounds, queued)
    except OSError as exc:
        return "FAIL errno %s" % errname(exc.errno)
    finally:
        rig.close()


def run_workers(env, count, rounds, timeout_ms):
    pipes = []
    for idx in range(count):
        rfd, wfd = os.pipe()
        pid = os.fork()
        if pid == 0:
            os.close(rfd)
            try:
                text = worker(env, idx, rounds, timeout_ms)
            except BaseException as exc:
                text = "FAIL exception %s" % exc
            os.write(wfd, text.encode())
            os._exit(0)
        os.close(wfd)
        pipes.append((pid, rfd))
    # Each round waits at most timeout_ms for its fence, so a worker that has
    # not reported within rounds * timeout_ms + 30 s is stuck (in an ioctl):
    # kill it and report it, instead of blocking until the shell wall timeout,
    # which stops only this parent.
    limit = rounds * timeout_ms / 1000.0 + 30
    deadline = time.monotonic() + limit
    data = dict((rfd, b"") for _, rfd in pipes)
    open_fds = set(data)
    while open_fds:
        left = deadline - time.monotonic()
        if left <= 0:
            break
        ready, _, _ = select.select(list(open_fds), [], [], left)
        for rfd in ready:
            chunk = os.read(rfd, 4096)
            if chunk:
                data[rfd] += chunk
            else:
                open_fds.discard(rfd)
    results = []
    for pid, rfd in pipes:
        stuck = rfd in open_fds
        if stuck:
            os.kill(pid, signal.SIGKILL)
        os.close(rfd)
        _, status = os.waitpid(pid, 0)
        text = data[rfd].decode(errors="replace") or "FAIL no result"
        if stuck:
            text = "FAIL worker pid %d gave no result within %.0f s (rounds %d x %d ms + 30 s), killed" % (
                pid, limit, rounds, timeout_ms)
        elif status != 0:
            text = "FAIL child status 0x%x: %s" % (status, text)
        results.append(text)
    return results


def worker_count(env):
    """--workers, or one per online CPU (at least 2, at most 16) when it is 0."""
    if env.args.workers:
        emit("INFO", "workers=%d (--workers override)" % env.args.workers)
        return env.args.workers
    cpus = os.cpu_count() or 2
    count = max(2, min(cpus, 16))
    emit("INFO", "workers=%d (detected: os.cpu_count()=%d, bounded to 2..16)" % (count, cpus))
    return count


def case_concurrent(env):
    env.need_submit()
    workers = worker_count(env)
    results = run_workers(env, workers, env.args.rounds, env.args.timeout_ms)
    for idx, text in enumerate(results):
        emit("INFO", "worker %d: %s" % (idx, text))
    bad = [(i, t) for i, t in enumerate(results) if not t.startswith("PASS")]
    if bad:
        raise Fail("%d of %d workers failed, first: worker %d %s" % (len(bad), workers, bad[0][0], bad[0][1]))
    return "%d processes x %d fenced submissions, each with its own fd and context" % (
        workers, env.args.rounds)


def case_concurrent_churn(env):
    env.need_submit()
    workers = worker_count(env)
    pid = os.fork()
    if pid == 0:
        end = time.monotonic() + 5
        try:
            while time.monotonic() < end:
                dev = Dev()
                made, _ = drain_to_max(dev, 32)
                for ctx in made:
                    dev.ctx_destroy(ctx)
                dev.close()
        except BaseException:
            os._exit(1)
        os._exit(0)
    results = run_workers(env, workers, env.args.rounds, env.args.timeout_ms)
    _, status = os.waitpid(pid, 0)
    bad = [t for t in results if not t.startswith("PASS")]
    if bad or status != 0:
        raise Fail("churn client status 0x%x, %d submitting workers failed, first: %s" % (
            status, len(bad), bad[0] if bad else "none"))
    return "%d submitting processes while another created/destroyed 32-context sets for 5 s" % workers


def case_concurrent_shared_fd(env):
    import threading
    env.need_submit()
    nthreads = worker_count(env)
    errors = []
    rigs = []
    shared = Dev()
    try:
        def run(idx):
            try:
                sub = Rig(env, dev=shared)
                rigs.append(sub)
                for _ in range(env.args.rounds):
                    stamp = sub.submit(sub.nop_ib())
                    sub.dev.wait(sub.ctx, stamp, env.args.timeout_ms)
            except BaseException as exc:
                errors.append("thread %d: %s" % (idx, exc))
        threads = [threading.Thread(target=run, args=(i,)) for i in range(nthreads)]
        for thr in threads:
            thr.start()
        for thr in threads:
            thr.join(env.args.timeout_ms / 1000.0 * env.args.rounds + 10)
            if thr.is_alive():
                raise Fail("thread did not finish, possible hang")
        if errors:
            raise Fail("; ".join(errors[:3]))
        return "%d threads sharing one fd (fd %d), one context each, %d submissions each" % (
            nthreads, shared.fd, env.args.rounds)
    finally:
        for sub in rigs:
            sub.close()
        shared.close()


# ------------------------------------------------------------- stability/kpi
def read_meminfo():
    out = {}
    with open("/proc/meminfo") as handle:
        for line in handle:
            parts = line.split()
            if parts[0] in ("MemAvailable:", "Slab:"):
                out[parts[0]] = int(parts[1])
    return out


def case_stab_submit(env):
    rig = Rig(env)
    try:
        threads0 = len(os.listdir("/proc/self/task"))
        mem0 = read_meminfo()
        for it in range(env.args.iterations):
            stamp = rig.submit(rig.write_ib(0, 0x5A000000 | (it & 0xFFFFFF)))
            fd = rig.dev.fence(rig.ctx, stamp)
            try:
                sig, err = fence_state(fd, env.args.timeout_ms / 1000.0)
            finally:
                os.close(fd)
            if not sig or err:
                raise Fail("iteration %d: fence ts %d signaled=%s error=%s" % (it, stamp, sig, err))
            got = rig.scratch.read32(0)
            if got != (0x5A000000 | (it & 0xFFFFFF)):
                raise Fail("iteration %d: scratch 0x%08x expected 0x%08x" % (
                    it, got, 0x5A000000 | (it & 0xFFFFFF)))
        mem1 = read_meminfo()
        threads1 = len(os.listdir("/proc/self/task"))
        if threads1 != threads0:
            raise Fail("thread count %d->%d" % (threads0, threads1))
        slab = mem1.get("Slab:", 0) - mem0.get("Slab:", 0)
        if slab > env.args.max_slab_kb:
            raise Fail("Slab grew %d kB over %d submissions (limit %d kB)" % (
                slab, env.args.iterations, env.args.max_slab_kb))
        return "%d submit+write+fence cycles, Slab %+d kB, MemAvailable %+d kB" % (
            env.args.iterations, slab, mem1.get("MemAvailable:", 0) - mem0.get("MemAvailable:", 0))
    finally:
        rig.close()


def case_stab_ctx(env):
    if env.args.cycles < 1 or env.args.max_contexts < 1:
        raise Fail("--cycles and --max-contexts must be >= 1 (got %d, %d)" % (
            env.args.cycles, env.args.max_contexts))
    limit = 0
    first = 0
    settles = 0
    dev = Dev()
    try:
        slab0 = read_meminfo().get("Slab:", 0)
        for cyc in range(env.args.cycles):
            got, attempts = settled_limit(lambda: (dev, False), env.args.max_contexts,
                                          "cycle %d" % cyc, limit or None)
            if attempts > 1:
                settles += 1
                emit("INFO", "cycle %d: limit %d after %d measurements (deferred context release)" % (
                    cyc, got, attempts))
            if cyc == 0:
                limit = first = got
                emit("INFO", "cycle 0: per-process context limit %d (ENOSPC/EBUSY)" % got)
            elif got > limit:
                emit("INFO", "cycle %d: limit %d above the reference %d, a release of an earlier "
                     "context was still pending when the reference was taken" % (cyc, got, limit))
                limit = got
            elif got < limit:
                raise Fail("cycle %d: limit %d, reference %d (context leak, still lower after "
                           "%.1f s of re-measuring)" % (cyc, got, limit, LIMIT_SETTLE_S))
        slab = read_meminfo().get("Slab:", 0) - slab0
        if slab > env.args.max_slab_kb:
            raise Fail("Slab grew %d kB over %d create-to-max cycles (limit %d kB)" % (
                slab, env.args.cycles, env.args.max_slab_kb))
        return "%d create-to-max(%d, first cycle %d)/destroy cycles, %d re-measured, Slab %+d kB" % (
            env.args.cycles, limit, first, settles, slab)
    finally:
        dev.close()


def stats(values):
    values = sorted(values)
    count = len(values)
    return (values[count // 2], values[0], values[-1],
            values[min(count - 1, (count * 99 + 99) // 100 - 1)])


def case_kpi(env):
    rig = Rig(env)
    try:
        retire, fence = [], []
        for it in range(env.args.warmup + env.args.samples):
            start = now_ns()
            stamp = rig.submit(rig.nop_ib())
            rig.dev.wait(rig.ctx, stamp, env.args.timeout_ms)
            lat_retire = (now_ns() - start) / 1000.0
            start = now_ns()
            stamp = rig.submit(rig.nop_ib())
            fd = rig.dev.fence(rig.ctx, stamp)
            try:
                sig, err = fence_state(fd, env.args.timeout_ms / 1000.0)
            finally:
                os.close(fd)
            lat_fence = (now_ns() - start) / 1000.0
            if not sig or err:
                raise Fail("sample %d fence ts %d signaled=%s error=%s" % (it, stamp, sig, err))
            if it >= env.args.warmup:
                retire.append(lat_retire)
                fence.append(lat_fence)
        out = []
        for name, vals, goal in (("submit_to_retire", retire, env.args.goal_retire_p99_us),
                                 ("submit_to_fence_signal", fence, env.args.goal_fence_p99_us)):
            med, low, high, p99 = stats(vals)
            emit("KPI", "%s us n=%d median=%.1f min=%.1f max=%.1f p99=%.1f" % (
                name, len(vals), med, low, high, p99))
            out.append("%s median %.1f us p99 %.1f us" % (name, med, p99))
            if goal and p99 > goal:
                raise Fail("%s p99 %.1f us above goal %d us" % (name, p99, goal))
        return "workload: 1 context, NOP IB, %d warm-up + %d samples; %s" % (
            env.args.warmup, env.args.samples, "; ".join(out))
    finally:
        rig.close()


def build_cases(env, mode):
    args = env.args
    table = {
        "ctx": [
            ("ctx_create_destroy", case_create_destroy, ()),
            ("ctx_destroy_invalid_id", case_destroy_invalid, ()),
            ("ctx_double_destroy", case_double_destroy, ()),
            ("ctx_destroy_foreign_fd", case_destroy_foreign, ()),
            ("ctx_every_priority", case_priorities, ()),
            ("ctx_all_flags_masked_or_rejected", case_flags_all, ()),
            ("ctx_create_to_max_destroy", case_max_destroy, (args,)),
            ("ctx_create_to_max_fd_close", case_max_close, (args,)),
        ],
        "submit": [
            ("submit_nop_ib_retire", case_nop_retire, (env,)),
            ("submit_mem_write_readback", case_mem_write, (env,)),
            ("wait_future_timestamp_rejected", case_wait_timeout, (env,)),
            ("submit_invalid_context", case_submit_invalid, (env,)),
            ("destroy_context_with_inflight_submits", case_destroy_busy, (env,)),
        ],
        "fence": [
            ("fence_signals_on_retire", case_fence_signals, (env,)),
            ("fence_on_retired_timestamp", case_fence_past, (env,)),
            ("fence_future_timestamp", case_fence_future, (env,)),
            ("fence_merge", case_fence_merge, (env,)),
            ("fence_invalid_requests", case_fence_invalid, (env,)),
            ("fence_server_cancel_on_ctx_destroy", case_fence_cancel, (env,)),
        ],
        "concurrency": [
            ("concurrent_processes_fenced_submit", case_concurrent, (env,)),
            ("concurrent_threads_shared_fd", case_concurrent_shared_fd, (env,)),
            ("concurrent_submit_with_context_churn", case_concurrent_churn, (env,)),
        ],
        "stability": [
            ("stability_submit_fence_cycles", case_stab_submit, (env,)),
            ("stability_context_create_to_max_cycles", case_stab_ctx, (env,)),
        ],
        "kpi": [("kpi_submit_retire_fence_latency", case_kpi, (env,))],
    }
    return table[mode]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=("ctx", "submit", "fence", "concurrency", "stability", "kpi"))
    parser.add_argument("--timeout-ms", type=int, default=5000)
    parser.add_argument("--iterations", type=int, default=1000)
    parser.add_argument("--cycles", type=int, default=200)
    parser.add_argument("--workers", type=int, default=0)
    parser.add_argument("--rounds", type=int, default=50)
    parser.add_argument("--samples", type=int, default=200)
    parser.add_argument("--warmup", type=int, default=20)
    parser.add_argument("--max-contexts", type=int, default=1024)
    parser.add_argument("--max-slab-kb", type=int, default=32768)
    parser.add_argument("--goal-retire-p99-us", type=int, default=0)
    parser.add_argument("--goal-fence-p99-us", type=int, default=0)
    args = parser.parse_args()
    env = Env(args)
    try:
        env.probe()
    except Skip as exc:
        emit("CASE", "probe SKIP %s" % exc)
        emit("SUMMARY", "pass=0 fail=0 skip=1")
        return 0
    except Fail as exc:
        emit("CASE", "probe FAIL %s" % exc)
        emit("SUMMARY", "pass=0 fail=1 skip=0")
        return 0
    emit("INFO", "mode=%s args=%s" % (args.mode, vars(args)))
    for name, func, fargs in build_cases(env, args.mode):
        env.case(name, func, *fargs)
    emit("SUMMARY", "pass=%d fail=%d skip=%d" % (
        env.counts["PASS"], env.counts["FAIL"], env.counts["SKIP"]))
    return 0


if __name__ == "__main__":
    sys.exit(main())
