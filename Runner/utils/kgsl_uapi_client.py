#!/usr/bin/env python3
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
"""Minimal KGSL UAPI client (ctypes) for cache maintenance validation.

Struct layouts and ioctl numbers follow the public msm_kgsl.h of the
qualcomm-linux/kgsl driver (KGSL_VERSION_MAJOR 3, KGSL_VERSION_MINOR 14).
They are LP64 layouts (unsigned long and size_t are 8 bytes), so the client
only runs on 64-bit userspace. CLIENT_UAPI_VERSION is checked against the
KGSL_PROP_VERSION the driver reports, an older driver is not driven.

  ioctls                         print the computed ioctl numbers
  cases [--modes LIST]           print the case names run would execute
  run [--device DEV] [--size-kib N] [--modes LIST] [--only SUBSTR]
                                 run every cache operation case
  concurrency [--device DEV] [--threads N] [--loops N] [--size-kib N]
                                 overlapping sync clients on shared and private
                                 buffers, with and without CPU background load,
                                 and a sync-versus-free race
  stability [--device DEV] [--iterations N] [--duration S] [--size-kib N]
            [--log FILE]         bounded repetition of the full alloc, map,
                                 sync, verify, free cycle with per-iteration
                                 resource checks
  kpi [--device DEV] [--samples N] [--warmup N] [--loops N] [--sizes-kib LIST]
      [--csv FILE] [--max-us N]  sync latency per cache mode and size

run prints one line per result on stdout:
  INFO <text>
  CASE <name> <PASS|FAIL|SKIP> <detail>
  SKIPALL <reason>               the device cannot be driven at all (no
                                 permission, non-LP64 userspace, older UAPI)
  FAILALL <reason>               the node exists but cannot be opened or its
                                 VERSION read (the GPU did not start)
and exits 0 when it ran, 2 when it could not run (SKIPALL printed), 3 when
the device failed (FAILALL printed).
Every CASE also checks, around its allocations, that the open fd count and
the per-process /sys/class/kgsl/kgsl/proc/<pid>/ counters are back at their
baseline once its buffers are freed.
"""

import argparse
import ctypes
import errno
import os
import sys
import time

CLIENT_UAPI_VERSION = (3, 14)

KGSL_IOC_TYPE = 0x09
_IOC_WRITE = 1
_IOC_READ = 2

CACHEMODE_SHIFT = 26
CACHEMODES = {"writecombine": 0, "uncached": 1, "writethrough": 2, "writeback": 3}
MEMFLAGS_USE_CPU_MAP = 1 << 28
MEMFLAGS_IOCOHERENT = 1 << 31
MEMFLAGS_SECURE = 1 << 3
CACHE_CLEAN = 1 << 0
CACHE_INV = 1 << 1
CACHE_FLUSH = CACHE_CLEAN | CACHE_INV
CACHE_RANGE = 1 << 31
KGSL_PROP_VERSION = 0x8
U64 = (1 << 64) - 1

PROT_READ = 1
PROT_WRITE = 2
MAP_SHARED = 1


def _ioc(direction, nr, struct):
    return (direction << 30) | (ctypes.sizeof(struct) << 16) | (KGSL_IOC_TYPE << 8) | nr


class GetProperty(ctypes.Structure):
    _fields_ = [("type", ctypes.c_uint), ("value", ctypes.c_void_p),
                ("sizebytes", ctypes.c_size_t)]


class Version(ctypes.Structure):
    _fields_ = [("drv_major", ctypes.c_uint), ("drv_minor", ctypes.c_uint),
                ("dev_major", ctypes.c_uint), ("dev_minor", ctypes.c_uint)]


class GpumemAlloc(ctypes.Structure):
    _fields_ = [("gpuaddr", ctypes.c_ulong), ("size", ctypes.c_size_t),
                ("flags", ctypes.c_uint)]


class GpumemAllocId(ctypes.Structure):
    _fields_ = [("id", ctypes.c_uint), ("flags", ctypes.c_uint),
                ("size", ctypes.c_size_t), ("mmapsize", ctypes.c_size_t),
                ("gpuaddr", ctypes.c_ulong), ("pad", ctypes.c_ulong * 2)]


class GpumemFreeId(ctypes.Structure):
    _fields_ = [("id", ctypes.c_uint), ("pad", ctypes.c_uint)]


class SharedmemFree(ctypes.Structure):
    _fields_ = [("gpuaddr", ctypes.c_ulong)]


class GpumemGetInfo(ctypes.Structure):
    _fields_ = [("gpuaddr", ctypes.c_ulong), ("id", ctypes.c_uint),
                ("flags", ctypes.c_uint), ("size", ctypes.c_size_t),
                ("mmapsize", ctypes.c_size_t), ("useraddr", ctypes.c_ulong),
                ("pad", ctypes.c_ulong * 4)]


class GpumemSyncCache(ctypes.Structure):
    _fields_ = [("gpuaddr", ctypes.c_ulong), ("id", ctypes.c_uint),
                ("op", ctypes.c_uint), ("offset", ctypes.c_size_t),
                ("length", ctypes.c_size_t)]


class GpumemSyncCacheBulk(ctypes.Structure):
    _fields_ = [("id_list", ctypes.c_void_p), ("count", ctypes.c_uint),
                ("op", ctypes.c_uint), ("pad", ctypes.c_uint * 2)]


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


class GpuobjSyncObj(ctypes.Structure):
    _fields_ = [("offset", ctypes.c_uint64), ("length", ctypes.c_uint64),
                ("id", ctypes.c_uint), ("op", ctypes.c_uint)]


class GpuobjSync(ctypes.Structure):
    _fields_ = [("objs", ctypes.c_uint64), ("obj_len", ctypes.c_uint),
                ("count", ctypes.c_uint)]


IOCTLS = {
    "DEVICE_GETPROPERTY": _ioc(_IOC_READ | _IOC_WRITE, 0x02, GetProperty),
    "SHAREDMEM_FREE": _ioc(_IOC_WRITE, 0x21, SharedmemFree),
    "GPUMEM_ALLOC": _ioc(_IOC_READ | _IOC_WRITE, 0x2F, GpumemAlloc),
    "GPUMEM_ALLOC_ID": _ioc(_IOC_READ | _IOC_WRITE, 0x34, GpumemAllocId),
    "GPUMEM_FREE_ID": _ioc(_IOC_READ | _IOC_WRITE, 0x35, GpumemFreeId),
    "GPUMEM_GET_INFO": _ioc(_IOC_READ | _IOC_WRITE, 0x36, GpumemGetInfo),
    "GPUMEM_SYNC_CACHE": _ioc(_IOC_WRITE, 0x37, GpumemSyncCache),
    "GPUMEM_SYNC_CACHE_BULK": _ioc(_IOC_READ | _IOC_WRITE, 0x3C, GpumemSyncCacheBulk),
    "GPUOBJ_ALLOC": _ioc(_IOC_READ | _IOC_WRITE, 0x45, GpuobjAlloc),
    "GPUOBJ_FREE": _ioc(_IOC_WRITE, 0x46, GpuobjFree),
    "GPUOBJ_INFO": _ioc(_IOC_READ | _IOC_WRITE, 0x47, GpuobjInfo),
    "GPUOBJ_SYNC": _ioc(_IOC_WRITE, 0x49, GpuobjSync),
}

_libc = ctypes.CDLL(None, use_errno=True)
_libc.ioctl.argtypes = [ctypes.c_int, ctypes.c_ulong, ctypes.c_void_p]
_libc.ioctl.restype = ctypes.c_int
_libc.mmap.argtypes = [ctypes.c_void_p, ctypes.c_size_t, ctypes.c_int,
                       ctypes.c_int, ctypes.c_int, ctypes.c_long]
_libc.mmap.restype = ctypes.c_void_p
_libc.munmap.argtypes = [ctypes.c_void_p, ctypes.c_size_t]
_libc.munmap.restype = ctypes.c_int


def errname(err):
    if err == 0:
        return "0"
    return "%s(%d)" % (errno.errorcode.get(err, "E?"), err)


def say(line):
    sys.stdout.write(line + "\n")
    sys.stdout.flush()


class Skip(Exception):
    pass


class Fail(Exception):
    pass


class Buf(object):
    def __init__(self, kind, mode):
        self.kind = kind
        self.mode_req = mode
        self.id = 0
        self.gpuaddr = 0
        self.size = 0
        self.mmapsize = 0
        self.flags = 0
        self.addr = None
        self.freed = False

    @property
    def cached(self):
        mode = (self.flags >> CACHEMODE_SHIFT) & 3
        return mode in (2, 3)

    @property
    def iocoherent(self):
        return bool(self.flags & MEMFLAGS_IOCOHERENT)

    @property
    def mode_actual(self):
        return (self.flags >> CACHEMODE_SHIFT) & 3


class Kgsl(object):
    def __init__(self, path):
        self.path = path
        self.fd = os.open(path, os.O_RDWR)
        self.page = os.sysconf("SC_PAGE_SIZE")
        self.bufs = []

    def close(self):
        for b in list(self.bufs):
            try:
                self.free(b)
            except Exception:
                pass
        os.close(self.fd)

    def ioctl(self, name, st):
        rc = _libc.ioctl(self.fd, IOCTLS[name], ctypes.byref(st) if st is not None else None)
        err = ctypes.get_errno() if rc != 0 else 0
        return err

    def version(self):
        v = Version()
        p = GetProperty(KGSL_PROP_VERSION, ctypes.cast(ctypes.byref(v), ctypes.c_void_p),
                        ctypes.sizeof(v))
        err = self.ioctl("DEVICE_GETPROPERTY", p)
        if err:
            raise Fail("KGSL_PROP_VERSION ioctl failed %s" % errname(err))
        return v.drv_major, v.drv_minor

    # allocation ------------------------------------------------------
    def alloc(self, kind, mode, size, extra=0):
        b = Buf(kind, mode)
        flags = (CACHEMODES[mode] << CACHEMODE_SHIFT) | extra
        if kind == "gpumem":
            a = GpumemAlloc(0, size, flags)
            err = self.ioctl("GPUMEM_ALLOC", a)
            if err:
                raise Fail("GPUMEM_ALLOC %s size=%d flags=0x%x" % (errname(err), size, flags))
            b.gpuaddr = a.gpuaddr
            gi = GpumemGetInfo(gpuaddr=a.gpuaddr)
            err = self.ioctl("GPUMEM_GET_INFO", gi)
            if err:
                self.ioctl("SHAREDMEM_FREE", SharedmemFree(a.gpuaddr))
                raise Fail("GPUMEM_GET_INFO %s gpuaddr=0x%x" % (errname(err), a.gpuaddr))
            b.id, b.flags, b.size, b.mmapsize = gi.id, gi.flags, gi.size, gi.mmapsize
        elif kind in ("gpumem_id", "svm"):
            if kind == "svm":
                flags |= MEMFLAGS_USE_CPU_MAP
            a = GpumemAllocId(flags=flags, size=size)
            err = self.ioctl("GPUMEM_ALLOC_ID", a)
            if err:
                raise Fail("GPUMEM_ALLOC_ID %s size=%d flags=0x%x" % (errname(err), size, flags))
            b.id, b.flags, b.size, b.mmapsize, b.gpuaddr = a.id, a.flags, a.size, a.mmapsize, a.gpuaddr
            if kind == "svm" and not (a.flags & MEMFLAGS_USE_CPU_MAP):
                self.bufs.append(b)
                self.free(b)
                raise Skip("SVM (USE_CPU_MAP) not granted by the driver, flags=0x%x" % a.flags)
        elif kind == "gpuobj":
            a = GpuobjAlloc(size=size, flags=flags)
            err = self.ioctl("GPUOBJ_ALLOC", a)
            if err:
                raise Fail("GPUOBJ_ALLOC %s size=%d flags=0x%x" % (errname(err), size, flags))
            b.id, b.mmapsize = a.id, a.mmapsize
            gi = GpuobjInfo(id=a.id)
            err = self.ioctl("GPUOBJ_INFO", gi)
            if err:
                self.ioctl("GPUOBJ_FREE", GpuobjFree(id=a.id))
                raise Fail("GPUOBJ_INFO %s id=%d" % (errname(err), a.id))
            b.gpuaddr, b.flags, b.size = gi.gpuaddr, gi.flags, gi.size
        else:
            raise Fail("unknown allocation kind %s" % kind)
        self.bufs.append(b)
        return b

    def map(self, b):
        length = b.mmapsize or b.size
        addr = _libc.mmap(None, length, PROT_READ | PROT_WRITE, MAP_SHARED,
                          self.fd, b.id * self.page)
        if addr is None or addr == ctypes.c_void_p(-1).value:
            err = ctypes.get_errno()
            raise Fail("mmap id=%d len=%d %s" % (b.id, length, errname(err)))
        b.addr = addr
        if b.kind == "svm":
            b.gpuaddr = addr

    def unmap(self, b):
        if b.addr:
            _libc.munmap(b.addr, b.mmapsize or b.size)
            b.addr = None

    def free(self, b):
        if b.freed:
            return 0
        self.unmap(b)
        if b.kind == "gpumem":
            err = self.ioctl("SHAREDMEM_FREE", SharedmemFree(b.gpuaddr))
        elif b.kind == "gpuobj":
            err = self.ioctl("GPUOBJ_FREE", GpuobjFree(id=b.id))
        else:
            err = self.ioctl("GPUMEM_FREE_ID", GpumemFreeId(id=b.id))
        b.freed = True
        if b in self.bufs:
            self.bufs.remove(b)
        return err

    # cache ops -------------------------------------------------------
    def sync(self, gpuaddr=0, bid=0, op=CACHE_FLUSH, offset=0, length=0):
        return self.ioctl("GPUMEM_SYNC_CACHE", GpumemSyncCache(gpuaddr, bid, op, offset, length))

    def sync_bulk(self, ids, op=CACHE_FLUSH, count=None, null_list=False, raw_ptr=None):
        arr = (ctypes.c_uint * max(len(ids), 1))(*ids)
        ptr = None if null_list else (raw_ptr if raw_ptr is not None else ctypes.addressof(arr))
        st = GpumemSyncCacheBulk(ptr, len(ids) if count is None else count, op)
        return self.ioctl("GPUMEM_SYNC_CACHE_BULK", st)

    def objsync(self, objs, count=None, obj_len=None, null_objs=False, raw=None):
        n = len(objs)
        arr = (GpuobjSyncObj * max(n, 1))(*objs)
        ptr = 0 if null_objs else (ctypes.addressof(arr) if raw is None else raw)
        st = GpuobjSync(ptr, ctypes.sizeof(GpuobjSyncObj) if obj_len is None else obj_len,
                        n if count is None else count)
        return self.ioctl("GPUOBJ_SYNC", st)


def pattern(size, seed):
    unit = bytes(((i * 131 + seed * 17 + 7) & 0xFF) for i in range(4096))
    return (unit * (size // 4096 + 1))[:size]


def write_buf(b, data):
    ctypes.memmove(b.addr, data, len(data))


def read_buf(b, n=None):
    return ctypes.string_at(b.addr, b.size if n is None else n)


# leak guard ----------------------------------------------------------------
def proc_counters(pid):
    """Numeric per-process counters of the KGSL sysfs proc directory."""
    root = "/sys/class/kgsl/kgsl/proc/%d" % pid
    out = {}
    try:
        names = sorted(os.listdir(root))
    except OSError:
        return None
    for n in names:
        if "max" in n:
            continue
        p = os.path.join(root, n)
        try:
            with open(p) as fh:
                txt = fh.read().strip()
            out[n] = int(txt.split()[0], 0)
        except (OSError, ValueError, IndexError):
            continue
    return out


def page_alloc():
    try:
        with open("/sys/class/kgsl/kgsl/page_alloc") as fh:
            return int(fh.read().split()[0])
    except (OSError, ValueError, IndexError):
        return None


def fd_count():
    return len(os.listdir("/proc/self/fd"))


class Guard(object):
    """fd count and per-process counters must return to the case baseline."""

    def __init__(self):
        self.fds = fd_count()
        self.cnt = proc_counters(os.getpid())
        self.pa = page_alloc()

    def check(self):
        problems = []
        deadline = time.monotonic() + 2.0
        while True:
            problems = []
            fds = fd_count()
            if fds != self.fds:
                problems.append("fd count %d -> %d" % (self.fds, fds))
            now = proc_counters(os.getpid())
            if self.cnt is not None and now is not None:
                for k in sorted(self.cnt):
                    if now.get(k, self.cnt[k]) != self.cnt[k]:
                        problems.append("proc counter %s %d -> %d" % (k, self.cnt[k], now[k]))
            if not problems or time.monotonic() >= deadline:
                break
            time.sleep(0.1)
        note = "guard fds=%d proc_counters=%s" % (
            fd_count(), "n/a" if self.cnt is None else str(len(self.cnt)))
        pa = page_alloc()
        if self.pa is not None and pa is not None:
            note += " page_alloc=%d->%d" % (self.pa, pa)
        return problems, note


# cases ---------------------------------------------------------------------
class Ctx(object):
    def __init__(self, dev, size, modes):
        self.dev = dev
        self.size = size
        self.modes = modes
        self.page = dev.page


def expect(label, err, want, out):
    ok = err == want
    out.append("%s=%s%s" % (label, errname(err), "" if ok else "(want %s)" % errname(want)))
    return ok


def case_sync(ctx, kind, mode):
    d = ctx.dev
    b = d.alloc(kind, mode, ctx.size)
    try:
        return case_sync_body(d, b, mode)
    finally:
        d.free(b)


def case_sync_body(d, b, mode):
    d.map(b)
    detail = ["id=%d gpuaddr=0x%x size=%d flags=0x%x cached=%d ioc=%d" % (
        b.id, b.gpuaddr, b.size, b.flags, b.cached, b.iocoherent)]
    bad = []
    if b.mode_actual != CACHEMODES[mode]:
        detail.append("cachemode granted=%d requested=%d" % (b.mode_actual, CACHEMODES[mode]))
    seed = 1
    for name, op in (("clean", CACHE_CLEAN), ("inv", CACHE_INV), ("flush", CACHE_FLUSH)):
        seed += 1
        data = pattern(b.size, seed)
        write_buf(b, data)
        if op == CACHE_INV:
            # invalidate after clean: the data is in memory, so it must survive
            if d.sync(0, b.id, CACHE_CLEAN):
                bad.append("clean-before-inv failed")
        steps = []
        e = d.sync(0, b.id, op)
        if not expect("%s_id" % name, e, 0, steps):
            bad.append(steps[-1])
        if b.gpuaddr:
            e = d.sync(b.gpuaddr, 0, op)
            if not expect("%s_addr" % name, e, 0, steps):
                bad.append(steps[-1])
        e = d.objsync([GpuobjSyncObj(0, 0, b.id, op)])
        if not expect("%s_gpuobj" % name, e, 0, steps):
            bad.append(steps[-1])
        e = d.sync(0, b.id, op | CACHE_RANGE, d.page, b.size - 2 * d.page)
        if not expect("%s_range" % name, e, 0, steps):
            bad.append(steps[-1])
        if read_buf(b) != data:
            bad.append("%s: CPU data pattern changed by the cache operation" % name)
        detail.append(" ".join(steps))
    if bad:
        raise Fail("; ".join(bad) + " | " + " | ".join(detail))
    return " | ".join(detail)


def neg_expectations(b):
    """Documented errno per negative probe for one buffer, from the driver:
    _kgsl_gpumem_sync_cache() rejects an op without CLEAN or INV with EINVAL
    first, then cached non-coherent memory goes through kgsl_cache_range_op()
    (zero or over 4 GiB length EINVAL, wrap or beyond the buffer ERANGE);
    uncached, write-combined and IO-coherent buffers accept the call."""
    checked = b.cached and not b.iocoherent
    return checked


def case_neg(ctx, name, mode):
    d = ctx.dev
    b = d.alloc("gpumem_id", mode, ctx.size)
    try:
        checked = neg_expectations(b)
        sz, pg = b.size, d.page
        probes = {
            "op_none": (0, 0, 0, errno.EINVAL),
            "op_range_only": (CACHE_RANGE, 0, sz, errno.EINVAL),
            "op_invalid_bits": (0x4, 0, 0, errno.EINVAL),
            "op_invalid_high_bits": (0x7FFFFFFC, 0, 0, errno.EINVAL),
            "op_all_bits": (0x7FFFFFFF, 0, 0, 0),
            "op_all_bits_range": (0xFFFFFFFF, 0, sz, 0),
            "op_inv_with_unknown_bits": (0xFFFFFFFE & ~CACHE_RANGE, 0, 0, 0),
            "range_zero_length": (CACHE_FLUSH | CACHE_RANGE, 0, 0,
                                  errno.EINVAL if checked else 0),
            "range_past_end": (CACHE_FLUSH | CACHE_RANGE, 0, sz + pg,
                               errno.ERANGE if checked else 0),
            "range_offset_past_end": (CACHE_CLEAN | CACHE_RANGE, sz, pg,
                                      errno.ERANGE if checked else 0),
            "range_offset_wrap": (CACHE_FLUSH | CACHE_RANGE, U64 - 0x7FF, 0x1000,
                                  errno.ERANGE if checked else 0),
            "range_length_over_4g": (CACHE_FLUSH | CACHE_RANGE, 0, 1 << 32,
                                     errno.EINVAL if checked else 0),
        }
        op, off, ln, want = probes[name]
        e = d.sync(0, b.id, op, off, ln)
        info = "op=0x%x offset=0x%x length=0x%x -> %s want %s (cached=%d ioc=%d flags=0x%x)" % (
            op, off, ln, errname(e), errname(want), b.cached, b.iocoherent, b.flags)
        if e != want:
            raise Fail(info)
        # the buffer must stay usable after a rejected or ignored request
        if d.sync(0, b.id, CACHE_FLUSH):
            raise Fail(info + "; follow-up valid flush failed")
        return info
    finally:
        d.free(b)


NEG_NAMES = ["op_none", "op_range_only", "op_invalid_bits", "op_invalid_high_bits",
             "op_all_bits", "op_all_bits_range", "op_inv_with_unknown_bits",
             "range_zero_length", "range_past_end", "range_offset_past_end",
             "range_offset_wrap", "range_length_over_4g"]


def case_ids_invalid(ctx, which):
    d = ctx.dev
    b = d.alloc("gpumem_id", "writeback", ctx.size)
    try:
        if which == "no_id_no_addr":
            args = (0, 0)
        elif which == "unknown_id":
            args = (0, 0x7FFFFFF0)
        elif which == "unmapped_gpuaddr":
            args = (0x1000, 0)
        elif which in ("freed_id", "freed_addr"):
            gpuaddr, bid = b.gpuaddr, b.id
            d.free(b)
            args = (0, bid) if which == "freed_id" else (gpuaddr, 0)
            if which == "freed_addr" and gpuaddr == 0:
                raise Skip("allocation returned no gpuaddr")
        else:
            raise Fail("unknown case")
        e = d.sync(args[0], args[1], CACHE_FLUSH)
        info = "gpuaddr=0x%x id=%d -> %s want EINVAL(22)" % (args[0], args[1], errname(e))
        if e != errno.EINVAL:
            raise Fail(info)
        return info
    finally:
        d.free(b)


IDS_INVALID = ["no_id_no_addr", "unknown_id", "unmapped_gpuaddr", "freed_id", "freed_addr"]


def case_svm_unmapped(ctx):
    d = ctx.dev
    b = d.alloc("svm", "writeback", ctx.size)
    try:
        info = "gpuaddr=0x%x flags=0x%x" % (b.gpuaddr, b.flags)
        e = d.sync(0, b.id, CACHE_FLUSH)
        if e:
            raise Fail("sync by id of an SVM buffer without CPU mapping -> %s want 0; %s" % (errname(e), info))
        e = d.sync(0x7F0000001000, 0, CACHE_FLUSH)
        if e != errno.EINVAL:
            raise Fail("sync by an unmapped SVM address -> %s want EINVAL(22); %s" % (errname(e), info))
        return info + " by_id=0 unmapped_addr=EINVAL"
    finally:
        d.free(b)


def case_svm_addr(ctx):
    d = ctx.dev
    b = d.alloc("svm", "writeback", ctx.size)
    try:
        d.map(b)
        write_buf(b, pattern(b.size, 9))
        e = d.sync(b.addr, 0, CACHE_FLUSH)
        if e:
            raise Fail("sync by the SVM CPU address 0x%x -> %s want 0" % (b.addr, errname(e)))
        e2 = d.sync(b.addr, 0, CACHE_CLEAN | CACHE_RANGE, d.page, d.page)
        if e2:
            raise Fail("ranged sync by the SVM CPU address -> %s want 0" % errname(e2))
        if read_buf(b) != pattern(b.size, 9):
            raise Fail("data changed after SVM address sync")
        return "svm cpu address 0x%x == gpuaddr, flush and ranged clean accepted" % b.addr
    finally:
        d.free(b)


def case_ioc(ctx, mode):
    d = ctx.dev
    b = d.alloc("gpumem_id", mode, ctx.size, MEMFLAGS_IOCOHERENT)
    try:
        if not b.iocoherent:
            raise Skip("driver did not grant KGSL_MEMFLAGS_IOCOHERENT (flags=0x%x), device is not IO-coherent" % b.flags)
        d.map(b)
        data = pattern(b.size, 5)
        write_buf(b, data)
        steps = []
        bad = []
        for lbl, op, off, ln in (("flush", CACHE_FLUSH, 0, 0), ("inv", CACHE_INV, 0, 0),
                                 ("range_past_end", CACHE_FLUSH | CACHE_RANGE, 0, b.size + d.page)):
            e = d.sync(0, b.id, op, off, ln)
            if not expect(lbl, e, 0, steps):
                bad.append(steps[-1])
        if read_buf(b) != data:
            bad.append("data changed")
        info = "flags=0x%x %s" % (b.flags, " ".join(steps))
        if bad:
            raise Fail("IO-coherent buffer cache ops must be accepted as no-ops: " + "; ".join(bad) + " | " + info)
        return info
    finally:
        d.free(b)


def make_bufs(ctx, n, modes, size):
    bufs = []
    for i in range(n):
        b = ctx.dev.alloc("gpumem_id", modes[i % len(modes)], size)
        ctx.dev.map(b)
        write_buf(b, pattern(b.size, i + 1))
        bufs.append(b)
    return bufs


def verify_bufs(bufs):
    return [b.id for i, b in enumerate(bufs) if read_buf(b) != pattern(b.size, i + 1)]


def free_all(ctx, bufs):
    for b in bufs:
        ctx.dev.free(b)


def case_bulk(ctx, name):
    d = ctx.dev
    page = d.page
    bufs = []
    try:
        if name in ("small_one", "small_mixed", "group_big", "duplicates", "unknown_ids"):
            n = {"small_one": 1, "small_mixed": 4, "group_big": 64, "duplicates": 3,
                 "unknown_ids": 2}[name]
            bufs = make_bufs(ctx, n, list(CACHEMODES), page * 4 if name == "group_big" else ctx.size)
            ids = [b.id for b in bufs]
            if name == "duplicates":
                ids = ids + ids + [ids[0]]
            if name == "unknown_ids":
                ids = ids + [0x7FFFFFF0, 0]
            for lbl, op in (("clean", CACHE_CLEAN), ("inv", CACHE_INV), ("flush", CACHE_FLUSH)):
                if op == CACHE_INV:
                    d.sync_bulk([b.id for b in bufs], CACHE_CLEAN)
                e = d.sync_bulk(ids, op)
                if e:
                    raise Fail("bulk %s count=%d -> %s want 0" % (lbl, len(ids), errname(e)))
            e = d.sync_bulk(ids, CACHE_FLUSH | CACHE_RANGE)
            if e:
                raise Fail("bulk flush with the RANGE bit set -> %s want 0 (the driver ignores it)" % errname(e))
            bad = verify_bufs(bufs)
            if bad:
                raise Fail("data corrupted in buffer ids %s after bulk sync" % bad)
            return "buffers=%d ids_passed=%d modes=%s all ops 0 and data intact" % (
                len(bufs), len(ids), ",".join(sorted(set(b.mode_req for b in bufs))))
        if name in ("count_zero", "null_list", "count_too_big", "bad_pointer", "op_none"):
            bufs = make_bufs(ctx, 1, ["writeback"], ctx.size)
            ids = [bufs[0].id]
            maxn = page // 4
            if name == "count_zero":
                e, want = d.sync_bulk(ids, CACHE_FLUSH, count=0), errno.EINVAL
            elif name == "null_list":
                e, want = d.sync_bulk(ids, CACHE_FLUSH, null_list=True), errno.EINVAL
            elif name == "count_too_big":
                e, want = d.sync_bulk(ids, CACHE_FLUSH, count=maxn + 1), errno.EINVAL
            elif name == "bad_pointer":
                e, want = d.sync_bulk(ids, CACHE_FLUSH, raw_ptr=0x10), errno.EFAULT
            else:
                # op validation happens per buffer and the bulk ioctl discards
                # the result of each buffer, so an invalid op is not reported
                e, want = d.sync_bulk(ids, 0), 0
            info = "%s -> %s want %s" % (name, errname(e), errname(want))
            if e != want:
                raise Fail(info)
            return info
        raise Fail("unknown bulk case")
    finally:
        free_all(ctx, bufs)


BULK_NAMES = ["small_one", "small_mixed", "group_big", "duplicates", "unknown_ids",
              "count_zero", "null_list", "count_too_big", "bad_pointer", "op_none"]


def case_objsync(ctx, name):
    d = ctx.dev
    bufs = []
    try:
        if name == "multi_mixed":
            bufs = make_bufs(ctx, 8, list(CACHEMODES), ctx.size)
            objs = []
            for i, b in enumerate(bufs):
                objs.append(GpuobjSyncObj(0, 0, b.id, (CACHE_CLEAN, CACHE_INV, CACHE_FLUSH)[i % 3]))
            for b in bufs:
                d.sync(0, b.id, CACHE_CLEAN)
            e = d.objsync(objs)
            if e:
                raise Fail("GPUOBJ_SYNC of %d objects -> %s want 0" % (len(objs), errname(e)))
            bad = verify_bufs(bufs)
            if bad:
                raise Fail("data corrupted in ids %s" % bad)
            return "objects=%d mixed ops and modes, data intact" % len(objs)
        if name == "max_count":
            bufs = make_bufs(ctx, 1, ["writeback"], ctx.size)
            objs = [GpuobjSyncObj(0, 0, bufs[0].id, CACHE_CLEAN) for _ in range(128)]
            e = d.objsync(objs)
            if e:
                raise Fail("GPUOBJ_SYNC with count=128 (the documented maximum) -> %s want 0" % errname(e))
            return "count=128 accepted"
        if name == "count_zero":
            e, want = d.objsync([GpuobjSyncObj(0, 0, 1, CACHE_FLUSH)], count=0), errno.EINVAL
        elif name == "count_129":
            objs = [GpuobjSyncObj(0, 0, 1, CACHE_FLUSH) for _ in range(129)]
            e, want = d.objsync(objs), errno.EINVAL
        elif name == "null_objs":
            e, want = d.objsync([GpuobjSyncObj(0, 0, 1, CACHE_FLUSH)], null_objs=True), errno.EFAULT
        elif name == "bad_pointer":
            e, want = d.objsync([GpuobjSyncObj(0, 0, 1, CACHE_FLUSH)], raw=0x10), errno.EFAULT
        elif name == "unknown_id":
            e, want = d.objsync([GpuobjSyncObj(0, 0, 0x7FFFFFF0, CACHE_FLUSH)]), 0
        elif name == "id_zero":
            e, want = d.objsync([GpuobjSyncObj(0, 0, 0, CACHE_FLUSH)]), 0
        elif name == "op_none":
            bufs = make_bufs(ctx, 1, ["writeback"], ctx.size)
            e, want = d.objsync([GpuobjSyncObj(0, 0, bufs[0].id, 0)]), errno.EINVAL
        elif name == "length_past_object":
            bufs = make_bufs(ctx, 1, ["writeback"], ctx.size)
            b = bufs[0]
            if not (b.cached and not b.iocoherent):
                raise Skip("buffer is not cached non-coherent memory (flags=0x%x), range checks do not apply" % b.flags)
            e, want = d.objsync([GpuobjSyncObj(0, b.size + d.page, b.id, CACHE_FLUSH | CACHE_RANGE)]), errno.ERANGE
        elif name == "obj_len_trailing_nonzero":
            # copy_struct_from_user(): a larger user struct with non-zero
            # trailing bytes is E2BIG
            n = ctypes.sizeof(GpuobjSyncObj)
            raw = (ctypes.c_ubyte * (n + 8))()
            raw[n] = 1
            bufs = make_bufs(ctx, 1, ["writeback"], ctx.size)
            struct_id = ctypes.c_uint.from_address(ctypes.addressof(raw) + 16)
            struct_id.value = bufs[0].id
            ctypes.c_uint.from_address(ctypes.addressof(raw) + 20).value = CACHE_FLUSH
            e = d.objsync([], count=1, obj_len=n + 8, raw=ctypes.addressof(raw))
            want = errno.E2BIG
        else:
            raise Fail("unknown objsync case")
        info = "%s -> %s want %s" % (name, errname(e), errname(want))
        if e != want:
            raise Fail(info)
        return info
    finally:
        free_all(ctx, bufs)


OBJSYNC_NAMES = ["multi_mixed", "max_count", "count_zero", "count_129", "null_objs",
                 "bad_pointer", "unknown_id", "id_zero", "op_none", "length_past_object",
                 "obj_len_trailing_nonzero"]
KINDS = ["gpumem", "gpumem_id", "gpuobj", "svm"]


def build_cases(modes):
    cases = []
    for kind in KINDS:
        for m in modes:
            cases.append(("sync_%s_%s" % (kind, m), lambda c, k=kind, mm=m: case_sync(c, k, mm)))
    for m in modes:
        for n in NEG_NAMES:
            cases.append(("neg_%s_%s" % (n, m), lambda c, nn=n, mm=m: case_neg(c, nn, mm)))
    for w in IDS_INVALID:
        cases.append(("neg_%s" % w, lambda c, ww=w: case_ids_invalid(c, ww)))
    cases.append(("svm_unmapped_cpu_range", case_svm_unmapped))
    cases.append(("svm_cpu_address", case_svm_addr))
    for n in BULK_NAMES:
        cases.append(("bulk_%s" % n, lambda c, nn=n: case_bulk(c, nn)))
    for n in OBJSYNC_NAMES:
        cases.append(("gpuobj_sync_%s" % n, lambda c, nn=n: case_objsync(c, nn)))
    for m in ("writeback", "writethrough"):
        cases.append(("iocoherent_%s" % m, lambda c, mm=m: case_ioc(c, mm)))
    return cases


def cmd_run(args):
    modes = args.modes.split()
    for m in modes:
        if m not in CACHEMODES:
            say("SKIPALL unknown cache mode %s" % m)
            return 2
    if ctypes.sizeof(ctypes.c_ulong) != 8:
        say("SKIPALL the KGSL struct layouts are LP64, this userspace is %d-bit" %
            (ctypes.sizeof(ctypes.c_ulong) * 8))
        return 2
    dev, rc = open_device(args.device)
    if rc:
        return rc
    ver = dev.ver
    say("INFO kgsl driver version=%d.%d client layouts=%d.%d page=%d size=%d modes=%s pid=%d" % (
        ver[0], ver[1], CLIENT_UAPI_VERSION[0], CLIENT_UAPI_VERSION[1], dev.page,
        args.size_kib * 1024, ",".join(modes), os.getpid()))
    if ver[0] != CLIENT_UAPI_VERSION[0] or ver[1] < CLIENT_UAPI_VERSION[1]:
        say("SKIPALL KGSL UAPI version %d.%d is older than the client struct layouts %d.%d" % (
            ver[0], ver[1], CLIENT_UAPI_VERSION[0], CLIENT_UAPI_VERSION[1]))
        return 2
    size = args.size_kib * 1024
    if size < 4 * dev.page:
        size = 4 * dev.page
    ctx = Ctx(dev, size, modes)
    say("INFO proc counters before=%s" % proc_counters(os.getpid()))
    for name, fn in build_cases(modes):
        if args.only and args.only not in name:
            continue
        guard = Guard()
        status, detail = "PASS", ""
        try:
            detail = fn(ctx)
        except Skip as exc:
            status, detail = "SKIP", str(exc)
        except Fail as exc:
            status, detail = "FAIL", str(exc)
        except Exception as exc:  # noqa: BLE001 - report every client error
            status, detail = "FAIL", "client exception %s: %s" % (type(exc).__name__, exc)
        for b in list(dev.bufs):
            dev.free(b)
            if status == "PASS":
                status, detail = "FAIL", "case left buffer id=%d allocated" % b.id
        problems, note = guard.check()
        if problems:
            status = "FAIL"
            detail = "leak: %s | %s" % ("; ".join(problems), detail)
        say("CASE %s %s %s | %s" % (name, status, detail.replace("\n", " "), note))
    dev.close()
    return 0


# shared command plumbing ---------------------------------------------------
def open_device(path):
    """Open the KGSL node and read its UAPI version. Returns (dev, 0), or
    (None, rc) after printing the reason. The runner has already proved the
    node is a character device, and opening it boots the GPU (kgsl_open ->
    first_open), so an open or VERSION failure is a FAIL (FAILALL, rc 3);
    only a permission refusal is a SKIP (SKIPALL, rc 2)."""
    try:
        dev = Kgsl(path)
    except OSError as exc:
        if exc.errno in (errno.EACCES, errno.EPERM):
            say("SKIPALL cannot open %s: %s, the run has no permission on the node" % (
                path, os.strerror(exc.errno)))
            return None, 2
        say("FAILALL cannot open %s: %s (%s), the GPU did not start" % (
            path, errname(exc.errno or 0), os.strerror(exc.errno or 0)))
        return None, 3
    try:
        dev.ver = dev.version()
    except Fail as exc:
        say("FAILALL %s" % exc)
        dev.close()
        return None, 3
    return dev, 0


def open_checked(args):
    """Open the device and check the UAPI version. Returns (dev, rc)."""
    if ctypes.sizeof(ctypes.c_ulong) != 8:
        say("SKIPALL the KGSL struct layouts are LP64, this userspace is %d-bit" %
            (ctypes.sizeof(ctypes.c_ulong) * 8))
        return None, 2
    dev, rc = open_device(args.device)
    if rc:
        return None, rc
    ver = dev.ver
    say("INFO kgsl driver version=%d.%d client layouts=%d.%d page=%d pid=%d" % (
        ver[0], ver[1], CLIENT_UAPI_VERSION[0], CLIENT_UAPI_VERSION[1], dev.page, os.getpid()))
    if ver[0] != CLIENT_UAPI_VERSION[0] or ver[1] < CLIENT_UAPI_VERSION[1]:
        say("SKIPALL KGSL UAPI version %d.%d is older than the client struct layouts %d.%d" % (
            ver[0], ver[1], CLIENT_UAPI_VERSION[0], CLIENT_UAPI_VERSION[1]))
        return None, 2
    return dev, 0


def cycle(d, kind, mode, size, seed, check_freed=True):
    """One full buffer life cycle with checks. Returns a short summary.

    check_freed=False is for callers whose threads share one device fd: ids
    come from the per-fd idr, so another thread may legitimately have been
    handed the freed id again and a sync of it then succeeds.
    """
    b = d.alloc(kind, mode, size)
    try:
        d.map(b)
        data = pattern(b.size, seed)
        write_buf(b, data)
        steps = (("clean", d.sync(0, b.id, CACHE_CLEAN)),
                 ("flush_addr", d.sync(b.gpuaddr, 0, CACHE_FLUSH) if b.gpuaddr else 0),
                 ("gpuobj", d.objsync([GpuobjSyncObj(0, 0, b.id, CACHE_FLUSH)])),
                 ("range_clean", d.sync(0, b.id, CACHE_CLEAN | CACHE_RANGE, 0, d.page)),
                 ("inv", d.sync(0, b.id, CACHE_INV)),
                 ("bulk", d.sync_bulk([b.id], CACHE_FLUSH)))
        bad = ["%s=%s" % (n, errname(e)) for n, e in steps if e]
        if bad:
            raise Fail("valid ops rejected: %s (flags=0x%x)" % (" ".join(bad), b.flags))
        if read_buf(b) != data:
            raise Fail("CPU data pattern changed by cache ops (id=%d flags=0x%x)" % (b.id, b.flags))
        e = d.sync(0, b.id, 0)
        if e != errno.EINVAL:
            raise Fail("op none -> %s want EINVAL(22)" % errname(e))
        bid = b.id
        d.free(b)
        e = d.sync(0, bid, CACHE_FLUSH) if check_freed else errno.EINVAL
        if e != errno.EINVAL:
            raise Fail("sync of freed id %d -> %s want EINVAL(22)" % (bid, errname(e)))
        return "id=%d flags=0x%x" % (bid, b.flags)
    finally:
        d.free(b)


def cmd_stability(args):
    dev, rc = open_checked(args)
    if rc:
        return rc
    modes = list(CACHEMODES)
    size = max(args.size_kib * 1024, 4 * dev.page)
    start = time.monotonic()
    log = open(args.log, "w") if args.log else None
    guard = Guard()
    fail = None
    done = skipped = 0
    kinds_done = {}
    step = max(args.iterations // 10, 1)
    say("INFO stability iterations=%d duration=%ds size=%d" % (args.iterations, args.duration, size))
    for i in range(args.iterations):
        if args.duration and time.monotonic() - start >= args.duration:
            say("INFO duration of %ds reached after %d iterations" % (args.duration, i))
            break
        kind, mode = KINDS[i % 4], modes[(i // 4) % 4]
        t0 = time.perf_counter()
        try:
            info = cycle(dev, kind, mode, size, i + 1)
            status = "ok"
            kinds_done[kind] = kinds_done.get(kind, 0) + 1
        except Skip as exc:
            skipped += 1
            info, status = str(exc), "skip"
        except Fail as exc:
            fail = "iteration %d (%s/%s): %s" % (i + 1, kind, mode, exc)
            info, status = str(exc), "FAIL"
        except Exception as exc:  # noqa: BLE001
            fail = "iteration %d (%s/%s): client exception %s: %s" % (i + 1, kind, mode, type(exc).__name__, exc)
            info, status = fail, "FAIL"
        us = (time.perf_counter() - t0) * 1e6
        if log:
            log.write("%d %s %s %s %.0fus %s\n" % (i + 1, kind, mode, status, us, info))
        if fail:
            break
        done += 1
        if (i + 1) % step == 0:
            probs, note = guard.check()
            say("INFO iteration %d/%d last=%s/%s %.0fus %s" % (i + 1, args.iterations, kind, mode, us, note))
            if probs:
                fail = "iteration %d: resource drift: %s" % (i + 1, "; ".join(probs))
                break
    probs, note = guard.check()
    if probs and not fail:
        fail = "resource drift after %d iterations: %s" % (done, "; ".join(probs))
    if not fail:
        try:
            v = dev.version()
            if v < CLIENT_UAPI_VERSION:
                fail = "driver version query changed to %s after the run" % (v,)
        except Fail as exc:
            fail = "driver stopped answering: %s" % exc
    dev.close()
    if log:
        log.close()
    if fail:
        say("CASE stability_cycles FAIL %s | completed=%d %s" % (fail, done, note))
    elif done - skipped <= 0:
        say("CASE stability_cycles SKIP no iteration executed a cache-op cycle (%d iterations, %d skipped) | %s" % (
            done, skipped, note))
    else:
        say("CASE stability_cycles PASS executed=%d skipped=%d per_kind=%s over %d modes, %.1fs | %s" % (
            done - skipped, skipped, sorted(kinds_done.items()), len(modes), time.monotonic() - start, note))
    return 0


def worker_run(fn, n, results):
    import threading
    threads = []
    for idx in range(n):
        t = threading.Thread(target=fn, args=(idx,))
        threads.append(t)
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    return results


def cmd_concurrency(args):
    import threading
    dev, rc = open_checked(args)
    if rc:
        return rc
    try:
        ncpu = len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        ncpu = os.cpu_count() or 1
    # 0 = one thread per CPU this process may run on (the runner passes the
    # count it detected); two is the fewest that can overlap.
    nthreads = args.threads if args.threads > 0 else max(2, ncpu)
    size = max(args.size_kib * 1024, 4 * dev.page)
    say("INFO concurrency threads=%d loops=%d cpus=%d size=%d" % (nthreads, args.loops, ncpu, size))

    def run_case(name, fn):
        guard = Guard()
        try:
            detail = fn()
            status = "PASS"
        except Skip as exc:
            status, detail = "SKIP", str(exc)
        except Fail as exc:
            status, detail = "FAIL", str(exc)
        except Exception as exc:  # noqa: BLE001
            status, detail = "FAIL", "client exception %s: %s" % (type(exc).__name__, exc)
        for b in list(dev.bufs):
            dev.free(b)
        probs, note = guard.check()
        if probs:
            status, detail = "FAIL", "leak: %s | %s" % ("; ".join(probs), detail)
        say("CASE %s %s %s | %s" % (name, status, detail, note))

    def shared(mode):
        b = dev.alloc("gpumem_id", mode, size)
        dev.map(b)
        data = pattern(b.size, 3)
        write_buf(b, data)
        dev.sync(0, b.id, CACHE_FLUSH)
        errs = []
        counts = [0] * nthreads
        start = threading.Barrier(nthreads)

        def work(idx):
            ops = (CACHE_CLEAN, CACHE_INV, CACHE_FLUSH)
            try:
                start.wait(timeout=30)
            except threading.BrokenBarrierError:
                errs.append("t%d: barrier broken" % idx)
                return
            for n in range(args.loops):
                op = ops[(n + idx) % 3]
                if n % 2:
                    e = dev.sync(0, b.id, op)
                elif n % 4 == 0:
                    e = dev.objsync([GpuobjSyncObj(0, 0, b.id, op)])
                else:
                    e = dev.sync(b.gpuaddr, 0, op | CACHE_RANGE, 0, dev.page * (1 + idx % 3))
                counts[idx] += 1
                if e:
                    errs.append("t%d loop %d op=0x%x -> %s" % (idx, n, op, errname(e)))
                    return
                if n % 16 == 0 and read_buf(b, dev.page) != data[:dev.page]:
                    errs.append("t%d loop %d: shared data changed" % (idx, n))
                    return
        worker_run(work, nthreads, None)
        if errs:
            raise Fail("; ".join(errs[:6]))
        if read_buf(b) != data:
            raise Fail("shared buffer data changed after concurrent sync")
        dev.free(b)
        return "threads=%d ops_per_thread=%s flags=0x%x data intact" % (nthreads, counts, b.flags)

    def private(background):
        pids = []
        if background:
            for _ in range(max(1, ncpu)):
                parent = os.getpid()
                pid = os.fork()
                if pid == 0:
                    try:
                        import signal
                        import ctypes
                        # PR_SET_PDEATHSIG=1: die with the client even when it is killed
                        ctypes.CDLL(None).prctl(1, signal.SIGKILL, 0, 0, 0)
                    except Exception:  # noqa: BLE001
                        pass
                    end = time.monotonic() + 600
                    while time.monotonic() < end and os.getppid() == parent:
                        t1 = time.monotonic() + 0.05
                        while time.monotonic() < t1:
                            pass
                    os._exit(0)
                pids.append(pid)
        try:
            errs = []
            done = [0] * nthreads
            skips = [0] * nthreads
            kinds = {}
            start = threading.Barrier(nthreads)

            def work(idx):
                try:
                    start.wait(timeout=30)
                except threading.BrokenBarrierError:
                    errs.append("t%d: barrier broken" % idx)
                    return
                modes = list(CACHEMODES)
                for n in range(args.loops):
                    kd = KINDS[(idx + n) % 4]
                    try:
                        cycle(dev, kd, modes[(idx + n // 4) % 4], size, idx * 1000 + n + 1,
                              check_freed=False)
                    except Skip:
                        skips[idx] += 1
                        continue
                    except Fail as exc:
                        errs.append("t%d loop %d: %s" % (idx, n, exc))
                        return
                    done[idx] += 1
                    kinds[kd] = kinds.get(kd, 0) + 1
            worker_run(work, nthreads, None)
            if errs:
                raise Fail("; ".join(errs[:6]))
            if sum(done) == 0:
                raise Skip("every cycle skipped (%d skipped), no cache-op cycle was exercised" % sum(skips))
            return "threads=%d executed_per_thread=%s skipped=%d executed_per_kind=%s background_procs=%d" % (
                nthreads, done, sum(skips), sorted(kinds.items()), len(pids))
        finally:
            for pid in pids:
                try:
                    os.kill(pid, 9)
                    os.waitpid(pid, 0)
                except OSError:
                    pass

    def race():
        bad = []
        total = [0, 0]
        for rnd in range(max(args.loops // 20, 5)):
            b = dev.alloc("gpumem_id", "writeback", size)
            bid = b.id
            stop = threading.Event()

            def work(idx):
                while not stop.is_set():
                    e = dev.sync(0, bid, CACHE_FLUSH)
                    if e == 0:
                        total[0] += 1
                    elif e == errno.EINVAL:
                        total[1] += 1
                        return
                    else:
                        bad.append("t%d round %d: %s" % (idx, rnd, errname(e)))
                        return
            ths = [threading.Thread(target=work, args=(i,)) for i in range(nthreads)]
            for t in ths:
                t.start()
            time.sleep(0.002)
            dev.free(b)
            for t in ths:
                t.join(10)
            stop.set()
            if any(t.is_alive() for t in ths):
                bad.append("round %d: a sync thread did not finish after the free" % rnd)
            e = dev.sync(0, bid, CACHE_FLUSH)
            if e != errno.EINVAL:
                bad.append("round %d: sync after free -> %s want EINVAL(22)" % (rnd, errname(e)))
        if bad:
            raise Fail("; ".join(bad[:6]))
        return "rounds=%d syncs_ok=%d ended_with_EINVAL=%d (only 0 or EINVAL allowed while freeing)" % (
            max(args.loops // 20, 5), total[0], total[1])

    for m in CACHEMODES:
        run_case("concurrent_shared_sync_%s" % m, lambda mm=m: shared(mm))
    run_case("concurrent_private_cycles", lambda: private(False))
    run_case("concurrent_private_cycles_cpu_load", lambda: private(True))
    run_case("concurrent_sync_vs_free_race", race)
    dev.close()
    return 0


def cmd_kpi(args):
    dev, rc = open_checked(args)
    if rc:
        return rc
    sizes = [int(x) for x in args.sizes_kib.split()]
    csv = open(args.csv, "w") if args.csv else None
    if csv:
        csv.write("mode,size_kib,op,median_us,min_us,max_us,samples,loops\n")
    say("INFO kpi samples=%d warmup=%d loops=%d sizes_kib=%s max_us=%s" % (
        args.samples, args.warmup, args.loops, sizes, args.max_us or "none"))
    say("INFO kpi table: mode size_kib op median_us min_us max_us (per ioctl, ranged whole buffer)")
    for mode in CACHEMODES:
        for kib in sizes:
            for opname, op in (("clean", CACHE_CLEAN), ("inv", CACHE_INV), ("flush", CACHE_FLUSH)):
                name = "kpi_sync_%s_%dkib_%s" % (mode, kib, opname)
                guard = Guard()
                try:
                    b = dev.alloc("gpumem_id", mode, kib * 1024)
                    dev.map(b)
                    write_buf(b, pattern(b.size, 1))
                    vals = []
                    err = 0
                    for s in range(args.warmup + args.samples):
                        t0 = time.perf_counter_ns()
                        for _ in range(args.loops):
                            err = dev.sync(0, b.id, op)
                            if err:
                                break
                        dt = (time.perf_counter_ns() - t0) / 1000.0 / args.loops
                        if err:
                            break
                        if s >= args.warmup:
                            vals.append(dt)
                    ok_data = read_buf(b) == pattern(b.size, 1) or op == CACHE_INV
                    cached = b.cached and not b.iocoherent
                    dev.free(b)
                    if err:
                        raise Fail("sync -> %s" % errname(err))
                    if not ok_data:
                        raise Fail("data changed during measurement")
                    vals.sort()
                    med = vals[len(vals) // 2]
                    line = "%s %d %s %.2f %.2f %.2f cached=%d" % (mode, kib, opname, med, vals[0], vals[-1], cached)
                    say("INFO kpi %s" % line)
                    if csv:
                        csv.write("%s,%d,%s,%.2f,%.2f,%.2f,%d,%d\n" % (
                            mode, kib, opname, med, vals[0], vals[-1], len(vals), args.loops))
                    probs, note = guard.check()
                    if probs:
                        raise Fail("leak: %s" % "; ".join(probs))
                    if args.max_us and cached and med > args.max_us:
                        raise Fail("median %.2f us exceeds the supplied goal %.2f us" % (med, args.max_us))
                    say("CASE %s PASS median=%.2fus min=%.2fus max=%.2fus samples=%d loops=%d | %s" % (
                        name, med, vals[0], vals[-1], len(vals), args.loops, note))
                except Fail as exc:
                    for bb in list(dev.bufs):
                        dev.free(bb)
                    say("CASE %s FAIL %s" % (name, exc))
    dev.close()
    if csv:
        csv.close()
    return 0


def main(argv):
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    sub = ap.add_subparsers(dest="cmd")
    sub.add_parser("ioctls")
    c = sub.add_parser("cases")
    c.add_argument("--modes", default="writecombine uncached writethrough writeback")
    r = sub.add_parser("run")
    r.add_argument("--device", default="/dev/kgsl-3d0")
    r.add_argument("--size-kib", type=int, default=256)
    r.add_argument("--modes", default="writecombine uncached writethrough writeback")
    r.add_argument("--only", default="")
    cc = sub.add_parser("concurrency")
    cc.add_argument("--device", default="/dev/kgsl-3d0")
    cc.add_argument("--threads", type=int, default=0)
    cc.add_argument("--loops", type=int, default=200)
    cc.add_argument("--size-kib", type=int, default=64)
    st = sub.add_parser("stability")
    st.add_argument("--device", default="/dev/kgsl-3d0")
    st.add_argument("--iterations", type=int, default=5000)
    st.add_argument("--duration", type=int, default=0)
    st.add_argument("--size-kib", type=int, default=64)
    st.add_argument("--log", default="")
    kp = sub.add_parser("kpi")
    kp.add_argument("--device", default="/dev/kgsl-3d0")
    kp.add_argument("--samples", type=int, default=9)
    kp.add_argument("--warmup", type=int, default=2)
    kp.add_argument("--loops", type=int, default=50)
    kp.add_argument("--sizes-kib", default="4 64 1024")
    kp.add_argument("--csv", default="")
    kp.add_argument("--max-us", type=float, default=0.0)
    args = ap.parse_args(argv)
    if args.cmd == "concurrency":
        return cmd_concurrency(args)
    if args.cmd == "stability":
        return cmd_stability(args)
    if args.cmd == "kpi":
        return cmd_kpi(args)
    if args.cmd == "ioctls":
        for k in sorted(IOCTLS):
            say("IOCTL %s 0x%08x" % (k, IOCTLS[k]))
        return 0
    if args.cmd == "cases":
        for name, _ in build_cases(args.modes.split()):
            say(name)
        return 0
    if args.cmd == "run":
        return cmd_run(args)
    ap.print_usage(sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
