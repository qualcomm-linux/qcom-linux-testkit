#!/usr/bin/env python3
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
#
# Bundled python3 ctypes client for the KGSL memory UAPI on /dev/kgsl-3d0.
# Ioctl numbers and struct layouts follow include/uapi/linux/msm_kgsl.h of
# qualcomm-linux/kgsl (tag v2.0.4, KGSL_CLIENT_LAYOUT below). The header is
# not copied, only the numeric ABI is reproduced.
#
# Output (stdout), one line each, parsed by Runner/utils/lib_kgsl.sh:
#   INFO <text>                      environment and measurements
#   CASE <name> <PASS|FAIL|SKIP> <detail>
#   KPI <size> <metric> <median> <min> <max> <unit> <samples>
#   RESULT <PASS|FAIL|SKIP> <text>   last line, exit 0 / 1 / 2
import argparse
import ctypes
import errno
import mmap as pymmap
import os
import random
import re
import sys
import threading
import time

KGSL_CLIENT_LAYOUT = "msm_kgsl.h v2.0.4 (64-bit LP64)"
MIN_DRV_MAJOR = 3

IOC_TYPE = 0x09
PAGE = os.sysconf("SC_PAGE_SIZE")


def _ioc(d, nr, size):
    return (d << 30) | (size << 16) | (IOC_TYPE << 8) | nr


class VersionS(ctypes.Structure):
    _fields_ = [("drv_major", ctypes.c_uint), ("drv_minor", ctypes.c_uint),
                ("dev_major", ctypes.c_uint), ("dev_minor", ctypes.c_uint)]


class GetProp(ctypes.Structure):
    _fields_ = [("type", ctypes.c_uint), ("value", ctypes.c_void_p),
                ("sizebytes", ctypes.c_size_t)]


class SharedFree(ctypes.Structure):
    _fields_ = [("gpuaddr", ctypes.c_ulong)]


class GpumemAlloc(ctypes.Structure):
    _fields_ = [("gpuaddr", ctypes.c_ulong), ("size", ctypes.c_size_t),
                ("flags", ctypes.c_uint)]


class GpumemAllocId(ctypes.Structure):
    _fields_ = [("id", ctypes.c_uint), ("flags", ctypes.c_uint),
                ("size", ctypes.c_size_t), ("mmapsize", ctypes.c_size_t),
                ("gpuaddr", ctypes.c_ulong), ("pad", ctypes.c_ulong * 2)]


class GpumemFreeId(ctypes.Structure):
    _fields_ = [("id", ctypes.c_uint), ("pad", ctypes.c_uint)]


class GpumemGetInfo(ctypes.Structure):
    _fields_ = [("gpuaddr", ctypes.c_ulong), ("id", ctypes.c_uint),
                ("flags", ctypes.c_uint), ("size", ctypes.c_size_t),
                ("mmapsize", ctypes.c_size_t), ("useraddr", ctypes.c_ulong),
                ("pad", ctypes.c_ulong * 4)]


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


class GpuobjSetInfo(ctypes.Structure):
    _fields_ = [("flags", ctypes.c_uint64), ("metadata", ctypes.c_uint64),
                ("id", ctypes.c_uint), ("metadata_len", ctypes.c_uint),
                ("type", ctypes.c_uint)]


# Expected LP64 sizes, checked by --selftest and at start (layout guard).
EXPECTED_SIZES = {GetProp: 24, SharedFree: 8, GpumemAlloc: 24,
                  GpumemAllocId: 48, GpumemFreeId: 8, GpumemGetInfo: 72,
                  GpuobjAlloc: 48, GpuobjFree: 32, GpuobjInfo: 48,
                  GpuobjSetInfo: 32}

IOCTL_GETPROPERTY = _ioc(3, 0x02, ctypes.sizeof(GetProp))
IOCTL_SHAREDMEM_FREE = _ioc(1, 0x21, ctypes.sizeof(SharedFree))
IOCTL_GPUMEM_ALLOC = _ioc(3, 0x2f, ctypes.sizeof(GpumemAlloc))
IOCTL_GPUMEM_ALLOC_ID = _ioc(3, 0x34, ctypes.sizeof(GpumemAllocId))
IOCTL_GPUMEM_FREE_ID = _ioc(3, 0x35, ctypes.sizeof(GpumemFreeId))
IOCTL_GPUMEM_GET_INFO = _ioc(3, 0x36, ctypes.sizeof(GpumemGetInfo))
IOCTL_GPUOBJ_ALLOC = _ioc(3, 0x45, ctypes.sizeof(GpuobjAlloc))
IOCTL_GPUOBJ_FREE = _ioc(1, 0x46, ctypes.sizeof(GpuobjFree))
IOCTL_GPUOBJ_INFO = _ioc(3, 0x47, ctypes.sizeof(GpuobjInfo))
IOCTL_GPUOBJ_SET_INFO = _ioc(1, 0x4C, ctypes.sizeof(GpuobjSetInfo))

KGSL_PROP_VERSION = 0x8
KGSL_PROP_SECURE_CTXT_SUPPORT = 0x24
F_SECURE = 1 << 3
F_USE_CPU_MAP = 1 << 28
F_GUARD_PAGE = 1 << 33
F_VBO = 1 << 34
ALIGN_SHIFT = 16
FREE_ON_EVENT = 1
SET_INFO_METADATA = 1
SET_INFO_TYPE = 2
METADATA_MAX = 64
MEMTYPE_SHIFT = 8

REFUSED = (errno.EINVAL, errno.ENOENT, errno.ENOMEM, errno.EFAULT,
           errno.E2BIG, errno.EFBIG, errno.EPERM, errno.EBUSY)
LIBC = ctypes.CDLL(None, use_errno=True)
LIBC.ioctl.argtypes = [ctypes.c_int, ctypes.c_ulong, ctypes.c_void_p]
LIBC.ioctl.restype = ctypes.c_int
LIBC.mmap.argtypes = [ctypes.c_void_p, ctypes.c_size_t, ctypes.c_int,
                      ctypes.c_int, ctypes.c_int, ctypes.c_long]
LIBC.mmap.restype = ctypes.c_void_p
LIBC.munmap.argtypes = [ctypes.c_void_p, ctypes.c_size_t]
LIBC.munmap.restype = ctypes.c_int
LIBC.read.argtypes = [ctypes.c_int, ctypes.c_void_p, ctypes.c_size_t]
LIBC.read.restype = ctypes.c_ssize_t
LIBC.write.argtypes = [ctypes.c_int, ctypes.c_void_p, ctypes.c_size_t]
LIBC.write.restype = ctypes.c_ssize_t
PROT_RW = 3
MAP_SHARED = 1
MAP_PRIVATE = 2
MAP_FIXED = 0x10
MAP_ANON = 0x20
MAP_FAILED = ctypes.c_void_p(-1).value


class Fail(Exception):
    pass


class Skip(Exception):
    pass


def ioctl(fd, req, st):
    if LIBC.ioctl(fd, req, ctypes.byref(st)) == 0:
        return 0
    return ctypes.get_errno()


def emap(fd, length, off, addr=None, flags=MAP_SHARED, prot=PROT_RW):
    """mmap; returns (address, errno)."""
    r = LIBC.mmap(addr, length, prot, flags, fd, off)
    if r == MAP_FAILED or r is None:
        return None, ctypes.get_errno()
    return r, 0


def emunmap(addr, length):
    LIBC.munmap(addr, length)


def en(e):
    return errno.errorcode.get(e, str(e)) if e else "OK"


def up(x, a):
    return (x + a - 1) // a * a


def cpu_access(addr, write):
    """Touch one byte through a pipe so the kernel, not this process, takes
    the page fault: returns 0 when the byte is accessible, else the errno
    (EFAULT). KGSL VMAs are VM_DONTCOPY, a forked child cannot probe them."""
    r, w = os.pipe()
    try:
        if write:
            os.write(w, b"\x5a")
            n = LIBC.read(r, addr, 1)
        else:
            n = LIBC.write(w, addr, 1)
        return 0 if n == 1 else (ctypes.get_errno() or errno.EIO)
    finally:
        os.close(r)
        os.close(w)


class Client(object):
    """One open KGSL fd with object, mapping and counter bookkeeping."""

    def __init__(self, path):
        self.path = path
        self.fd = os.open(path, os.O_RDWR)
        self.ids = set()
        self.maps = []
        self.addrs = set()
        # SVM mmaps this client expects KGSL to refuse with EBUSY; each one
        # may log "_get_svm_area: pid <pid> ... failed error -16"
        # (kgsl_get_unmapped_area), which lib_kgsl.sh discounts by this count
        self.svm_ebusy = 0
        self.secure_warn = 0

    def close(self):
        self.cleanup()
        os.close(self.fd)

    def cleanup(self):
        for a, n in self.maps:
            emunmap(a, n)
        self.maps = []
        for i in sorted(self.ids):
            st = GpuobjFree()
            st.id = i
            ioctl(self.fd, IOCTL_GPUOBJ_FREE, st)
        self.ids = set()
        for a in sorted(self.addrs):
            st = SharedFree()
            st.gpuaddr = a
            ioctl(self.fd, IOCTL_SHAREDMEM_FREE, st)
        self.addrs = set()

    def getprop_version(self):
        v = VersionS()
        g = GetProp()
        g.type = KGSL_PROP_VERSION
        g.value = ctypes.cast(ctypes.byref(v), ctypes.c_void_p).value
        g.sizebytes = ctypes.sizeof(v)
        e = ioctl(self.fd, IOCTL_GETPROPERTY, g)
        return e, v

    def getprop_u32(self, prop):
        v = ctypes.c_uint(0)
        g = GetProp()
        g.type = prop
        g.value = ctypes.cast(ctypes.byref(v), ctypes.c_void_p).value
        g.sizebytes = ctypes.sizeof(v)
        e = ioctl(self.fd, IOCTL_GETPROPERTY, g)
        return e, v.value

    def obj_alloc(self, size, flags=0, va_len=0, meta=None):
        a = GpuobjAlloc()
        a.size, a.flags, a.va_len = size, flags, va_len
        buf = None
        if meta is not None:
            buf = ctypes.create_string_buffer(meta, len(meta))
            a.metadata = ctypes.addressof(buf)
            a.metadata_len = len(meta)
        e = ioctl(self.fd, IOCTL_GPUOBJ_ALLOC, a)
        if e == 0:
            self.ids.add(a.id)
        return e, a

    def obj_free(self, i, flags=0, priv=0, typ=0, ln=0):
        st = GpuobjFree()
        st.id, st.flags, st.priv, st.type, st.len = i, flags, priv, typ, ln
        e = ioctl(self.fd, IOCTL_GPUOBJ_FREE, st)
        if e == 0:
            self.ids.discard(i)
        return e

    def obj_info(self, i):
        st = GpuobjInfo()
        st.id = i
        return ioctl(self.fd, IOCTL_GPUOBJ_INFO, st), st

    def obj_setinfo(self, i, flags, meta=None, typ=0, mlen=None):
        st = GpuobjSetInfo()
        st.id, st.flags, st.type = i, flags, typ
        buf = None
        if meta is not None:
            buf = ctypes.create_string_buffer(meta, len(meta))
            st.metadata = ctypes.addressof(buf)
            st.metadata_len = len(meta) if mlen is None else mlen
        return ioctl(self.fd, IOCTL_GPUOBJ_SET_INFO, st)

    def mem_alloc_id(self, size, flags=0):
        a = GpumemAllocId()
        a.size, a.flags = size, flags
        e = ioctl(self.fd, IOCTL_GPUMEM_ALLOC_ID, a)
        if e == 0:
            self.ids.add(a.id)
        return e, a

    def mem_free_id(self, i):
        st = GpumemFreeId()
        st.id = i
        e = ioctl(self.fd, IOCTL_GPUMEM_FREE_ID, st)
        if e == 0:
            self.ids.discard(i)
        return e

    def mem_alloc(self, size, flags=0):
        a = GpumemAlloc()
        a.size, a.flags = size, flags
        e = ioctl(self.fd, IOCTL_GPUMEM_ALLOC, a)
        if e == 0:
            self.addrs.add(a.gpuaddr)
        return e, a

    def mem_free_addr(self, addr):
        st = SharedFree()
        st.gpuaddr = addr
        e = ioctl(self.fd, IOCTL_SHAREDMEM_FREE, st)
        if e == 0:
            self.addrs.discard(addr)
        return e

    def mem_info(self, gpuaddr=0, i=0):
        st = GpumemGetInfo()
        st.gpuaddr, st.id = gpuaddr, i
        return ioctl(self.fd, IOCTL_GPUMEM_GET_INFO, st), st

    def map_id(self, i, length, off=None, addr=None, flags=MAP_SHARED):
        r, e = emap(self.fd, length, (i * PAGE) if off is None else off,
                    addr, flags)
        if r is not None:
            self.maps.append((r, length))
        return r, e

    def unmap(self, addr, length):
        emunmap(addr, length)
        self.maps = [m for m in self.maps if m[0] != addr]


def pattern(n, seed=0):
    base = bytes(bytearray((i * 7 + seed) & 0xff for i in range(251)))
    return (base * (n // len(base) + 1))[:n]


def mem_write(addr, data):
    ctypes.memmove(addr, data, len(data))


def mem_read(addr, n):
    return ctypes.string_at(addr, n)


class Guard(object):
    """Per-process counter and fd baseline, checked after every case."""

    def __init__(self, fd_path="/proc/self/fd"):
        self.dir = "/sys/class/kgsl/kgsl/proc/%d" % os.getpid()
        self.fd_path = fd_path
        self.skipped = set()
        self.base = self.snap()
        emit("INFO", "guard-skipped *_max counters: %s" %
             (",".join(sorted(self.skipped)) or "none"))
        live = set(self.base or {})
        unpaired = sorted(n for n in self.skipped if n[:-4] not in live)
        emit("INFO", "guard-unpaired *_max counters (no live counter guarded): %s" %
             (",".join(unpaired) or "none"))
        self.fds = self.nfds()

    def nfds(self):
        try:
            return len(os.listdir(self.fd_path))
        except OSError:
            return -1

    def snap(self):
        out = {}
        try:
            names = sorted(os.listdir(self.dir))
        except OSError:
            return None
        for n in names:
            # *_max files are running peak statistics: a peak never falls
            # after free, so it cannot show a leak. The live counter of the
            # same name without the suffix (when the driver exports one) is
            # guarded. Skipped names, and those with no live counterpart, are
            # printed once (INFO guard-skipped / guard-unpaired) so the
            # exclusion can be audited from the console log.
            if n.endswith("_max"):
                self.skipped.add(n)
                continue
            p = os.path.join(self.dir, n)
            if not os.path.isfile(p):
                continue
            try:
                with open(p) as f:
                    t = f.read().strip()
                if re.match(r"^-?\d+$", t):
                    out[n] = int(t)
            except (OSError, ValueError):
                pass
        return out

    def check(self, settle=3.0):
        """Return an error text, or '' when counters and fds are at baseline."""
        end = time.monotonic() + settle
        while True:
            problems = []
            cur = self.snap()
            if self.base is not None and cur is not None:
                for k in sorted(self.base):
                    if cur.get(k) != self.base[k]:
                        problems.append("proc counter %s %s -> %s" %
                                        (k, self.base[k], cur.get(k)))
            nf = self.nfds()
            if nf != self.fds:
                problems.append("fd count %d -> %d" % (self.fds, nf))
            if not problems or time.monotonic() >= end:
                return "; ".join(problems[:6])
            time.sleep(0.1)


def emit(kind, *a):
    sys.stdout.write(" ".join([kind] + [str(x) for x in a]) + "\n")
    sys.stdout.flush()


class Runner(object):
    def __init__(self, cl, guard):
        self.cl = cl
        self.guard = guard
        self.counts = {"PASS": 0, "FAIL": 0, "SKIP": 0}

    def run(self, name, fn, *args):
        status, detail = "PASS", ""
        try:
            detail = fn(self.cl, *args) or ""
        except Fail as x:
            status, detail = "FAIL", str(x)
        except Skip as x:
            status, detail = "SKIP", str(x)
        except Exception as x:  # client defect or unexpected kernel reply
            status, detail = "FAIL", "client exception %s: %s" % (type(x).__name__, x)
        self.cl.cleanup()
        leak = self.guard.check()
        if leak:
            status = "FAIL"
            detail = (detail + " | leak guard: " + leak).strip(" |")
        self.counts[status] += 1
        emit("CASE", name, status, detail.replace("\n", " ") or "ok")


def need(cond, msg):
    if not cond:
        raise Fail(msg)


def alloc_ok(cl, size, flags=0, **kw):
    e, a = cl.obj_alloc(size, flags, **kw)
    if e == errno.ENOMEM:
        raise Skip("ENOMEM allocating %d bytes flags=%#x" % (size, flags))
    need(e == 0, "gpuobj alloc size=%d flags=%#x failed errno=%s" % (size, flags, en(e)))
    return a


SIZES = [4096, 65536, 1 << 20, 16 << 20, 64 << 20]
ALIGNS = {"default": 0, "64k": 16, "1m": 20, "2m": 21}


# ---------------------------------------------------------------- functional
def c_gpuobj_alloc_align(cl, align_name):
    sh = ALIGNS[align_name]
    rows, done = [], 0
    for size in SIZES:
        e, a = cl.obj_alloc(size, sh << ALIGN_SHIFT)
        if e == errno.ENOMEM:
            rows.append("%d:ENOMEM" % size)
            continue
        need(e == 0, "size=%d align=%s errno=%s" % (size, align_name, en(e)))
        e2, i = cl.obj_info(a.id)
        need(e2 == 0, "GPUOBJ_INFO id=%d errno=%s" % (a.id, en(e2)))
        need(i.size >= size and i.size % PAGE == 0,
             "info size=%d for request=%d" % (i.size, size))
        need(a.mmapsize >= size, "mmapsize=%d < size=%d" % (a.mmapsize, size))
        if sh:
            need(i.gpuaddr % (1 << sh) == 0,
                 "gpuaddr=%#x not %s aligned (size=%d)" % (i.gpuaddr, align_name, size))
        need(i.gpuaddr != 0, "gpuaddr is zero")
        e3 = cl.obj_free(a.id)
        need(e3 == 0, "free id=%d errno=%s" % (a.id, en(e3)))
        rows.append("%d:id=%d,gpuaddr=%#x" % (size, a.id, i.gpuaddr))
        done += 1
    if not done:
        raise Skip("every size returned ENOMEM")
    return "; ".join(rows)


def c_gpumem_legacy(cl):
    rows = []
    for sh in (0, 16, 20, 21):
        for size in (4096, 1 << 20):
            e, a = cl.mem_alloc(size, sh << ALIGN_SHIFT)
            need(e == 0, "GPUMEM_ALLOC size=%d align=%d errno=%s" % (size, sh, en(e)))
            need(a.gpuaddr != 0, "gpuaddr zero")
            if sh:
                need(a.gpuaddr % (1 << sh) == 0,
                     "gpuaddr=%#x not aligned 2^%d" % (a.gpuaddr, sh))
            e, i = cl.mem_info(gpuaddr=a.gpuaddr)
            need(e == 0, "GET_INFO by addr errno=%s" % en(e))
            need(i.size >= size, "info size=%d < %d" % (i.size, size))
            e = cl.mem_free_addr(a.gpuaddr)
            need(e == 0, "SHAREDMEM_FREE errno=%s" % en(e))
            e = cl.mem_free_addr(a.gpuaddr)
            need(e in REFUSED, "double SHAREDMEM_FREE returned %s" % en(e))
            rows.append("%d/2^%d:%#x" % (size, sh, a.gpuaddr))
    return "; ".join(rows)


def c_gpumem_alloc_id(cl):
    rows = []
    for sh in (0, 16, 20, 21):
        e, a = cl.mem_alloc_id(1 << 20, sh << ALIGN_SHIFT)
        need(e == 0, "GPUMEM_ALLOC_ID align=%d errno=%s" % (sh, en(e)))
        need(a.id != 0, "id is zero")
        need(a.mmapsize >= (1 << 20), "mmapsize=%d" % a.mmapsize)
        if sh:
            need(a.gpuaddr % (1 << sh) == 0, "gpuaddr=%#x unaligned 2^%d" % (a.gpuaddr, sh))
        e, i = cl.mem_info(i=a.id)
        need(e == 0, "GET_INFO by id errno=%s" % en(e))
        need(i.id == a.id and i.size >= (1 << 20) and i.mmapsize == a.mmapsize,
             "info id=%d size=%d mmapsize=%d vs alloc id=%d mmapsize=%d" %
             (i.id, i.size, i.mmapsize, a.id, a.mmapsize))
        if i.gpuaddr:
            need(i.gpuaddr == a.gpuaddr,
                 "info gpuaddr=%#x != alloc gpuaddr=%#x" % (i.gpuaddr, a.gpuaddr))
        e, j = cl.mem_info(gpuaddr=a.gpuaddr)
        need(e == 0 and j.size == i.size, "GET_INFO by addr errno=%s" % en(e))
        e = cl.mem_free_id(a.id)
        need(e == 0, "FREE_ID errno=%s" % en(e))
        e = cl.mem_free_id(a.id)
        need(e in REFUSED, "double FREE_ID returned %s" % en(e))
        rows.append("align2^%d id=%d gpuaddr=%#x" % (sh, a.id, a.gpuaddr))
    return "; ".join(rows)


def c_get_info_negative(cl):
    rows = []
    for label, kw in (("bad-id", {"i": 0xffffffff}),
                      ("bad-addr", {"gpuaddr": 0xdeadb000}),
                      ("zero-struct", {}),
                      ("bad-id-zero-addr", {"i": 0x7fffffff, "gpuaddr": 0})):
        e, _ = cl.mem_info(**kw)
        need(e in REFUSED, "GPUMEM_GET_INFO %s returned %s" % (label, en(e)))
        rows.append("%s=%s" % (label, en(e)))
    e, _ = cl.obj_info(0xffffffff)
    need(e in REFUSED, "GPUOBJ_INFO bad id returned %s" % en(e))
    rows.append("gpuobj-bad-id=%s" % en(e))
    e, _ = cl.obj_info(0)
    need(e in REFUSED, "GPUOBJ_INFO id 0 returned %s" % en(e))
    rows.append("gpuobj-id0=%s" % en(e))
    return "; ".join(rows)


def c_alloc_invalid_sizes(cl):
    rows = []
    bad = [0, (1 << 64) - 1, (1 << 64) - PAGE, 1 << 63, (1 << 63) + PAGE]
    for s in bad:
        e, _ = cl.obj_alloc(s)
        need(e in REFUSED, "GPUOBJ_ALLOC size=%#x returned %s" % (s, en(e)))
        rows.append("obj:%#x=%s" % (s, en(e)))
        e, _ = cl.mem_alloc_id(s)
        need(e in REFUSED, "GPUMEM_ALLOC_ID size=%#x returned %s" % (s, en(e)))
        e, _ = cl.mem_alloc(s)
        need(e in REFUSED, "GPUMEM_ALLOC size=%#x returned %s" % (s, en(e)))
    return "; ".join(rows)


def c_alloc_unaligned_size(cl):
    rows = []
    for s in (1, 100, PAGE + 1, 65536 + 1):
        e, a = cl.obj_alloc(s)
        if e != 0:
            need(e in REFUSED, "size=%d returned %s" % (s, en(e)))
            rows.append("%d:refused=%s" % (s, en(e)))
            continue
        e2, i = cl.obj_info(a.id)
        need(e2 == 0 and i.size >= s and i.size % PAGE == 0,
             "size=%d accepted but info size=%d errno=%s" % (s, i.size, en(e2)))
        need(cl.obj_free(a.id) == 0, "free failed")
        rows.append("%d:rounded=%d" % (s, i.size))
    return "; ".join(rows)


def c_alloc_align_overflow(cl):
    rows = []
    for al in (0x40, 0x80, 0xff):
        e, a = cl.obj_alloc(PAGE, al << ALIGN_SHIFT)
        if e == 0:
            e2, i = cl.obj_info(a.id)
            need(e2 == 0 and i.gpuaddr % PAGE == 0, "accepted align=%#x but gpuaddr=%#x" % (al, i.gpuaddr))
            need(cl.obj_free(a.id) == 0, "free failed")
            rows.append("%#x:accepted" % al)
        else:
            need(e in REFUSED, "align=%#x returned %s" % (al, en(e)))
            rows.append("%#x:refused=%s" % (al, en(e)))
    return "; ".join(rows)


def c_free_negative(cl):
    rows = []
    for i in (0, 0xffffffff, 0x7fffffff):
        e = cl.obj_free(i)
        need(e in REFUSED, "GPUOBJ_FREE id=%#x returned %s" % (i, en(e)))
        rows.append("id%#x=%s" % (i, en(e)))
    need(cl.mem_free_id(0xffffffff) in REFUSED, "FREE_ID bad id accepted")
    need(cl.mem_free_addr(0xdeadb000) in REFUSED, "SHAREDMEM_FREE bad addr accepted")
    a = alloc_ok(cl, PAGE)
    tries = (("bad-event-type", dict(flags=FREE_ON_EVENT, typ=0xff, ln=0, priv=0)),
             ("bad-priv-len", dict(flags=FREE_ON_EVENT, typ=1, ln=0xffff, priv=0)),
             ("bad-priv-ptr", dict(flags=FREE_ON_EVENT, typ=1, ln=8, priv=0xdead0000)))
    for label, kw in tries:
        e = cl.obj_free(a.id, **kw)
        need(e in REFUSED, "GPUOBJ_FREE %s returned %s" % (label, en(e)))
        e2, _ = cl.obj_info(a.id)
        need(e2 == 0, "object destroyed by refused free (%s), info errno=%s" % (label, en(e2)))
        rows.append("%s=%s" % (label, en(e)))
    # kgsl_ioctl_gpuobj_free() only looks at KGSL_GPUOBJ_FREE_ON_EVENT: other
    # flag bits are ignored and the object is freed at once
    e = cl.obj_free(a.id, flags=0x80)
    need(e == 0, "GPUOBJ_FREE flags=0x80 (no FREE_ON_EVENT) returned %s, the driver frees at once" % en(e))
    e2, _ = cl.obj_info(a.id)
    need(e2 in REFUSED, "object still present after GPUOBJ_FREE flags=0x80, info errno=%s" % en(e2))
    rows.append("unknown-flags=freed")
    e = cl.obj_free(a.id)
    need(e in REFUSED, "double GPUOBJ_FREE returned %s" % en(e))
    rows.append("double=%s" % en(e))
    return "; ".join(rows)


def c_free_after_reuse(cl):
    a = alloc_ok(cl, 1 << 20)
    old_id, old_addr = a.id, cl.obj_info(a.id)[1].gpuaddr
    need(cl.obj_free(old_id) == 0, "free A failed")
    b = alloc_ok(cl, 1 << 20)
    e = cl.obj_free(old_id)
    if b.id == old_id:
        return "id %d reused by new object, stale-id check not applicable (addr %#x)" % (old_id, old_addr)
    need(e in REFUSED, "stale id=%d free returned %s while id=%d is live" % (old_id, en(e), b.id))
    e2, _ = cl.obj_info(b.id)
    need(e2 == 0, "live object id=%d lost after stale free, errno=%s" % (b.id, en(e2)))
    return "stale id=%d refused=%s, live id=%d intact" % (old_id, en(e), b.id)


def c_mmap_bounds(cl):
    a = alloc_ok(cl, 1 << 20)
    ms = a.mmapsize
    rows = []
    full, e = cl.map_id(a.id, ms)
    need(full is not None, "full mmap(%d) errno=%s" % (ms, en(e)))
    # get_mmap_entry(): the length must be the footprint or the object size,
    # anything else is -ERANGE
    r, e = emap(cl.fd, ms // 2, a.id * PAGE)
    if r is not None:
        emunmap(r, ms // 2)
        raise Fail("partial mmap(%d) of a %d-byte object unexpectedly succeeded" % (ms // 2, ms))
    need(e == errno.ERANGE, "partial mmap(%d) errno=%s, expected ERANGE" % (ms // 2, en(e)))
    rows.append("partial=%s" % en(e))
    second, e = cl.map_id(a.id, ms)
    need(second is not None, "second full mmap(%d) errno=%s" % (ms, en(e)))
    need(second != full, "two mappings share address %#x" % full)
    mem_write(full, pattern(4096, 3))
    need(mem_read(second, 4096) == pattern(4096, 3), "second mapping does not see CPU writes of the first")
    for label, ln, off in (("zero-length", 0, a.id * PAGE),
                           ("longer-than-mmapsize", ms + PAGE, a.id * PAGE),
                           ("pgoff-zero", ms, 0),
                           ("pgoff-max", ms, 0x7ffffffffffff000),
                           ("pgoff-overflow", ms, -PAGE)):
        r, e = emap(cl.fd, ln, off)
        if r is not None:
            emunmap(r, ln)
            raise Fail("mmap %s unexpectedly succeeded at %#x" % (label, r))
        need(e != 0, "mmap %s failed without errno" % label)
        rows.append("%s=%s" % (label, en(e)))
    # the object still maps after the refused attempts
    again, e = cl.map_id(a.id, ms)
    need(again is not None, "remap after refused mmaps errno=%s" % en(e))
    need(mem_read(again, 4096) == pattern(4096, 3), "remap lost data")
    return "mmapsize=%d; %s" % (ms, "; ".join(rows))


def c_mmap_integrity(cl):
    rows = []
    for size in (4096, 65536, 1 << 20, 16 << 20):
        e, a = cl.obj_alloc(size)
        if e == errno.ENOMEM:
            rows.append("%d:ENOMEM" % size)
            continue
        need(e == 0, "alloc %d errno=%s" % (size, en(e)))
        m1, e1 = cl.map_id(a.id, size)
        m2, e2 = cl.map_id(a.id, size)
        need(m1 is not None and m2 is not None, "mmap size=%d errno=%s/%s" % (size, en(e1), en(e2)))
        need(m1 != m2, "two mappings share address %#x" % m1)
        data = pattern(size, size & 0xff)
        mem_write(m1, data)
        need(mem_read(m2, size) == data, "size=%d: write via map1 not visible via map2" % size)
        mem_write(m2 + size - 16, b"\xa5" * 16)
        need(mem_read(m1 + size - 16, 16) == b"\xa5" * 16, "size=%d: tail write not visible" % size)
        cl.unmap(m1, size)
        cl.unmap(m2, size)
        m3, e3 = cl.map_id(a.id, size)
        need(m3 is not None, "remap after unmap errno=%s" % en(e3))
        need(mem_read(m3, size - 16) == data[:size - 16], "size=%d: data lost across unmap/remap" % size)
        cl.unmap(m3, size)
        need(cl.obj_free(a.id) == 0, "free failed")
        rows.append("%d:ok" % size)
    return "; ".join(rows)


def c_guard_page_bounds(cl):
    rows = []
    for flags, label in ((F_GUARD_PAGE, "guard-page"), (0, "plain")):
        a = alloc_ok(cl, 64 * 1024, flags)
        size, ms = a.size, a.mmapsize
        # kgsl_memdesc_footprint(): a guard-page object maps one extra page
        if flags & F_GUARD_PAGE:
            need(ms == up(size + PAGE, PAGE), "%s: mmapsize=%d, expected size+page=%d" % (label, ms, up(size + PAGE, PAGE)))
        else:
            need(ms in (size, up(size + PAGE, PAGE)), "%s: mmapsize=%d for size=%d" % (label, ms, size))
        # reserve a PROT_NONE window so the byte after the mapping is known
        # to be unmapped, then place the KGSL mapping at its start
        total = ms + 2 * PAGE
        rsv, e = emap(-1, total, 0, None, MAP_PRIVATE | MAP_ANON, 0)
        need(rsv is not None, "reserve window errno=%s" % en(e))
        m, e = cl.map_id(a.id, ms, addr=rsv, flags=MAP_SHARED | MAP_FIXED)
        need(m == rsv, "MAP_FIXED KGSL mapping errno=%s" % en(e))
        for off, what in ((0, "first byte"), (size - 1, "last byte")):
            for wr in (True, False):
                e = cpu_access(m + off, wr)
                need(e == 0, "%s: %s of the %s errno=%s" % (label, "write" if wr else "read", what, en(e)))
        # past the object: the guard page (kgsl_paged_vmfault SIGBUS) or the
        # PROT_NONE reserve, then past the whole mapping
        for off, what in ((size, "byte after the object"), (ms, "byte after the mapping")):
            e = cpu_access(m + off, True)
            need(e == errno.EFAULT, "%s: write to the %s (offset %d) errno=%s, expected EFAULT" % (label, what, off, en(e)))
        cl.unmap(m, ms)
        emunmap(rsv + ms, 2 * PAGE)
        need(cl.obj_free(a.id) == 0, "free failed")
        rows.append("%s:size=%d mmapsize=%d fault past object" % (label, size, ms))
    return "; ".join(rows)


def c_metadata_type(cl):
    rows = []
    a = alloc_ok(cl, PAGE, meta=b"kgsl-test-meta")
    need(cl.obj_info(a.id)[0] == 0, "info after alloc-with-metadata failed")
    for label, md in (("printable", b"kgsl-set-printable"), ("unprintable", b"\x01\xfe\x00bin\x7f")):
        e = cl.obj_setinfo(a.id, SET_INFO_METADATA, md)
        need(e == 0, "SET_INFO metadata %s errno=%s" % (label, en(e)))
        rows.append("%s=OK" % label)
    e = cl.obj_setinfo(a.id, SET_INFO_METADATA, b"A" * (METADATA_MAX + 1))
    # the driver truncates to the maximum, or refuses; it must not corrupt
    need(e == 0 or e in REFUSED, "oversize metadata returned %s" % en(e))
    rows.append("oversize=%s" % en(e))
    e = cl.obj_setinfo(a.id, SET_INFO_TYPE, typ=9)
    need(e == 0, "SET_INFO type errno=%s" % en(e))
    e = cl.obj_setinfo(0xffffffff, SET_INFO_METADATA, b"x")
    need(e in REFUSED, "SET_INFO bad id returned %s" % en(e))
    rows.append("badid=%s" % en(e))
    e, _ = cl.obj_alloc(PAGE, 0, meta=b"B" * (METADATA_MAX + 1))
    if e == 0:
        rows.append("alloc-oversize-meta=accepted")
    else:
        need(e in REFUSED, "alloc oversize metadata returned %s" % en(e))
        rows.append("alloc-oversize-meta=%s" % en(e))
    need(cl.obj_info(a.id)[0] == 0, "object unusable after set_info")
    return "; ".join(rows)


def c_too_big(cl):
    rows = []
    with open("/proc/meminfo") as f:
        tot = int(re.search(r"MemTotal:\s+(\d+)", f.read()).group(1)) * 1024
    # The driver has no MemTotal-relative size check: on a 2 GiB board a
    # 2*MemTotal request is attempted and drives the system into the OOM
    # killer (LAVA job 756777, qrb2210-rb1). The MemTotal-relative size is
    # probed only above 64 GiB, where lemans-evk refused it with EINVAL
    # (job 756771); 1 TiB is always probed.
    sizes = [1 << 40]
    if tot * 2 >= 1 << 36:
        sizes.insert(0, up(tot * 2, PAGE))
    else:
        emit("INFO", "2*MemTotal=%d is below 64 GiB: not probed, the driver could satisfy it and exhaust memory" % (tot * 2))
    for s in sizes:
        e, _ = cl.obj_alloc(s)
        need(e in REFUSED, "GPUOBJ_ALLOC size=%d (MemTotal=%d) returned %s" % (s, tot, en(e)))
        e2, _ = cl.mem_alloc_id(s)
        need(e2 in REFUSED, "GPUMEM_ALLOC_ID size=%d returned %s" % (s, en(e2)))
        rows.append("%d=%s/%s" % (s, en(e), en(e2)))
    a = alloc_ok(cl, PAGE)
    need(cl.obj_free(a.id) == 0, "driver unusable after oversize requests")
    return "; ".join(rows)


def c_flag_bits(cl):
    rows, accepted = [], 0
    probes = [("all-ones", (1 << 64) - 1), ("high-32", 0xffffffff00000000), ("low-32", 0xffffffff)]
    probes += [("bit%d" % b, 1 << b) for b in range(64) if not (ALIGN_SHIFT <= b < 24)]
    # Without a secure MMU, gpumem_alloc_entry() refuses KGSL_MEMFLAGS_SECURE
    # with EOPNOTSUPP (check_and_warn_secured(), which also raises a one-time
    # kernel WARN that the fault gate reports). Non-VBO probes carrying the bit
    # must get exactly that errno; VBO probes are refused earlier with EINVAL.
    e, secure = cl.getprop_u32(KGSL_PROP_SECURE_CTXT_SUPPORT)
    need(e == 0, "KGSL_PROP_SECURE_CTXT_SUPPORT errno=%s" % en(e))
    rows.append("secure=%s" % ("supported" if secure else "unsupported"))
    if not secure:
        emit("INFO", "secure MMU unsupported: SECURE probes expect EOPNOTSUPP; kgsl check_and_warn_secured() WARNs once on the first one")
        cl.secure_warn = 1
    for label, fl in probes:
        outs = []
        for _ in range(2):
            e, a = cl.obj_alloc(PAGE, fl)
            outs.append(e)
            if e == 0:
                need(cl.obj_free(a.id) == 0, "free after flags=%#x failed" % fl)
            elif e == errno.ENOMEM:
                pass
            elif not secure and fl & F_SECURE and not fl & F_VBO:
                need(e == errno.EOPNOTSUPP, "flags=%#x (SECURE, no secure MMU) returned %s, expected EOPNOTSUPP" % (fl, en(e)))
            else:
                need(e in REFUSED, "flags=%#x returned %s" % (fl, en(e)))
            if not secure and fl & F_SECURE and not fl & F_VBO:
                need(e != 0, "flags=%#x (SECURE) accepted without a secure MMU" % fl)
        need(outs[0] == outs[1], "flags=%#x inconsistent outcome %s then %s" % (fl, en(outs[0]), en(outs[1])))
        if outs[0] == 0:
            accepted += 1
        rows.append("%s=%s" % (label, en(outs[0])))
    return "accepted=%d/%d: %s" % (accepted, len(probes), " ".join(rows))


def c_live_set(cl):
    live = []
    for n in range(48):
        size = [PAGE, 8192, 65536, 1 << 20][n % 4]
        e, a = cl.obj_alloc(size)
        need(e == 0, "alloc %d errno=%s" % (n, en(e)))
        e2, i = cl.obj_info(a.id)
        need(e2 == 0, "info errno=%s" % en(e2))
        live.append((a.id, i.gpuaddr, i.size))
    ids = [x[0] for x in live]
    need(len(set(ids)) == len(ids), "duplicate ids among live objects")
    spans = sorted((g, g + s, i) for i, g, s in live)
    for k in range(1, len(spans)):
        need(spans[k][0] >= spans[k - 1][1],
             "live objects id=%d and id=%d overlap in GPU VA" % (spans[k - 1][2], spans[k][2]))
    for i in ids:
        need(cl.obj_free(i) == 0, "free id=%d failed" % i)
    return "48 live objects: unique ids, disjoint GPU VA ranges"


FUNCTIONAL = ([("gpuobj_alloc_align_" + n, c_gpuobj_alloc_align, n) for n in ALIGNS] + [
    ("gpumem_alloc_legacy_free", c_gpumem_legacy),
    ("gpumem_alloc_id_info_free", c_gpumem_alloc_id),
    ("gpumem_get_info_negative", c_get_info_negative),
    ("alloc_invalid_sizes_refused", c_alloc_invalid_sizes),
    ("alloc_unaligned_size", c_alloc_unaligned_size),
    ("alloc_align_overflow", c_alloc_align_overflow),
    ("free_negative_paths", c_free_negative),
    ("free_after_id_reuse", c_free_after_reuse),
    ("mmap_bounds_and_remap", c_mmap_bounds),
    ("mmap_data_integrity", c_mmap_integrity),
    ("guard_page_bounds", c_guard_page_bounds),
    ("metadata_and_type_set_info", c_metadata_type),
    ("too_big_alloc_refused", c_too_big),
    ("flag_bits_consistent", c_flag_bits),
    ("live_set_unique_disjoint", c_live_set),
])


# ----------------------------------------------------------------------- SVM
def svm_map(cl, size, sh=0, hint=None, flags=0):
    a = alloc_ok(cl, size, F_USE_CPU_MAP | (sh << ALIGN_SHIFT) | flags)
    m, e = cl.map_id(a.id, a.mmapsize, addr=hint)
    return a, m, e


def svm_map_refused(cl, a, label, addr=None, flags=MAP_SHARED):
    """An SVM object takes its GPU address from its first CPU mapping and
    keeps it until freed: _gpu_set_svm_region() returns -EBUSY for any later
    mmap of the object."""
    m, e = cl.map_id(a.id, a.mmapsize, addr=addr, flags=flags)
    if m is not None:
        raise Fail("%s of SVM id=%d unexpectedly mapped at %#x" % (label, a.id, m))
    need(e == errno.EBUSY, "%s of SVM id=%d errno=%s, expected EBUSY" % (label, a.id, en(e)))
    cl.svm_ebusy += 1
    return e


def svm_check(cl, a, m, sh, label):
    need(m is not None, "%s mmap failed" % label)
    if sh:
        need(m % (1 << sh) == 0, "%s: CPU address %#x not aligned 2^%d" % (label, m, sh))
    e, i = cl.obj_info(a.id)
    need(e == 0, "%s: info errno=%s" % (label, en(e)))
    need(i.gpuaddr == m, "%s: GPU address %#x != CPU mapping %#x" % (label, i.gpuaddr, m))


def s_basic(cl):
    a, m, e = svm_map(cl, 65536)
    need(m is not None, "mmap(NULL) errno=%s" % en(e))
    svm_check(cl, a, m, 0, "svm-basic")
    d = pattern(65536, 9)
    mem_write(m, d)
    need(mem_read(m, 65536) == d, "readback through the SVM mapping differs")
    e = svm_map_refused(cl, a, "second mapping")
    return "gpuaddr=cpu=%#x id=%d; second mapping=%s" % (m, a.id, en(e))


def s_align(cl, sh):
    rows = []
    for size in (PAGE, 65536, 1 << 20, 4 << 20):
        a, m, e = svm_map(cl, size, sh)
        need(m is not None, "size=%d mmap errno=%s" % (size, en(e)))
        svm_check(cl, a, m, sh, "size=%d" % size)
        mem_write(m, b"z" * 64)
        rows.append("%d@%#x" % (size, m))
        cl.unmap(m, a.mmapsize)
        need(cl.obj_free(a.id) == 0, "free failed")
    return "; ".join(rows)


def _free_hint(size, align):
    r, e = emap(-1, size + align, 0, None, MAP_PRIVATE | MAP_ANON, 0)
    if r is None:
        raise Skip("cannot find a free hint range errno=%s" % en(e))
    emunmap(r, size + align)
    return up(r, align)


def s_hint(cl, hint_align):
    size = 1 << 20
    hint = _free_hint(size, 2 << 20)
    hint = up(hint, hint_align)
    a, m, e = svm_map(cl, size, 0, hint)
    need(m is not None, "mmap with free hint %#x errno=%s" % (hint, en(e)))
    svm_check(cl, a, m, 0, "hint")
    return "hint=%#x got=%#x honored=%s" % (hint, m, m == hint)


def s_hint_vs_align(cl):
    hint = _free_hint(1 << 20, 4 << 20) + 65536
    a = alloc_ok(cl, 1 << 20, F_USE_CPU_MAP | (21 << ALIGN_SHIFT))
    m, e = cl.map_id(a.id, a.mmapsize, addr=hint)
    if m is None:
        need(e in REFUSED, "mmap errno=%s" % en(e))
        return "64K-aligned hint %#x refused for 2M object: %s" % (hint, en(e))
    svm_check(cl, a, m, 21, "hint-vs-align")
    return "hint=%#x relocated to 2M-aligned %#x" % (hint, m)


def s_overlap(cl):
    size = 1 << 20
    a, m, e = svm_map(cl, size)
    need(m is not None, "A mmap errno=%s" % en(e))
    b = alloc_ok(cl, size, F_USE_CPU_MAP)
    hint = m + size - PAGE
    mb, e = cl.map_id(b.id, b.mmapsize, addr=hint)
    if mb is None:
        need(e in REFUSED, "overlapping hint errno=%s" % en(e))
        return "overlapping hint refused: %s" % en(e)
    need(mb + b.mmapsize <= m or mb >= m + a.mmapsize,
         "B [%#x,%#x) overlaps A [%#x,%#x)" % (mb, mb + b.mmapsize, m, m + a.mmapsize))
    svm_check(cl, b, mb, 0, "B")
    return "hint %#x relocated, B=%#x A=%#x" % (hint, mb, m)


def s_fragment(cl):
    rnd = random.Random(7)
    live = []
    for n in range(32):
        size = rnd.choice([PAGE, 65536, 1 << 20, 256 << 10])
        a, m, e = svm_map(cl, size)
        need(m is not None, "mmap %d errno=%s" % (n, en(e)))
        svm_check(cl, a, m, 0, "obj%d" % n)
        mem_write(m, pattern(64, n))
        live.append((a, m, size, n))
    keep = []
    for k, (a, m, size, n) in enumerate(live):
        if k % 2:
            cl.unmap(m, a.mmapsize)
            need(cl.obj_free(a.id) == 0, "free failed")
        else:
            keep.append((a, m, size, n))
    for n in range(16):
        a, m, e = svm_map(cl, rnd.choice([PAGE, 65536, 1 << 20]))
        need(m is not None, "refill %d errno=%s" % (n, en(e)))
        svm_check(cl, a, m, 0, "refill%d" % n)
        keep.append((a, m, a.mmapsize, 100 + n))
    spans = sorted((m, m + a.mmapsize) for a, m, _, _ in keep)
    for k in range(1, len(spans)):
        need(spans[k][0] >= spans[k - 1][1], "mappings %#x and %#x overlap" % (spans[k - 1][0], spans[k][0]))
    for a, m, size, n in keep:
        if n < 32:
            need(mem_read(m, 64) == pattern(64, n), "obj%d data corrupted by neighbours" % n)
    return "%d live SVM mappings disjoint, survivors intact" % len(keep)


def s_out_of_range(cl):
    rows = []
    for hint in (0xfffffffffffff000, 0xffff000000000000, 1 << 52):
        a = alloc_ok(cl, 65536, F_USE_CPU_MAP)
        m, e = cl.map_id(a.id, a.mmapsize, addr=hint)
        if m is None:
            need(e in REFUSED, "hint %#x errno=%s" % (hint, en(e)))
            rows.append("%#x:%s" % (hint, en(e)))
        else:
            need(m != hint and m < (1 << 52), "hint %#x mapped at out-of-range %#x" % (hint, m))
            svm_check(cl, a, m, 0, "hint%#x" % hint)
            rows.append("%#x:relocated=%#x" % (hint, m))
        if m:
            cl.unmap(m, a.mmapsize)
        need(cl.obj_free(a.id) == 0, "free failed")
    return "; ".join(rows)


def s_remap(cl):
    a, m, e = svm_map(cl, 1 << 20)
    need(m is not None, "mmap errno=%s" % en(e))
    svm_check(cl, a, m, 0, "first")
    mem_write(m, pattern(4096, 5))
    svm_map_refused(cl, a, "second mapping while mapped")
    cl.unmap(m, a.mmapsize)
    # the GPU address stays bound to the first CPU address after munmap
    e, i = cl.obj_info(a.id)
    need(e == 0, "info after munmap errno=%s" % en(e))
    need(i.gpuaddr == m, "GPU address %#x changed after munmap (was %#x)" % (i.gpuaddr, m))
    svm_map_refused(cl, a, "remap after munmap")
    rsv, e = emap(-1, a.mmapsize, 0, m, MAP_PRIVATE | MAP_ANON | MAP_FIXED, 0)
    need(rsv == m, "re-reserve %#x errno=%s" % (m, en(e)))
    svm_map_refused(cl, a, "MAP_FIXED remap at the bound address", addr=m, flags=MAP_SHARED | MAP_FIXED)
    emunmap(rsv, a.mmapsize)
    need(cl.obj_free(a.id) == 0, "free after refused remaps failed")
    # the address range is reusable by a new SVM object once freed
    b, mb, e = svm_map(cl, 1 << 20)
    need(mb is not None, "new SVM object after free errno=%s" % en(e))
    svm_check(cl, b, mb, 0, "after-free")
    return "first=%#x; remap refused EBUSY while mapped, after munmap and MAP_FIXED; gpuaddr kept; new object at %#x" % (m, mb)


SVM = [("svm_cpu_map_basic", s_basic),
       ("svm_align_64k", s_align, 16), ("svm_align_1m", s_align, 20), ("svm_align_2m", s_align, 21),
       ("svm_hint_page", s_hint, PAGE), ("svm_hint_64k", s_hint, 65536),
       ("svm_hint_vs_2m_align", s_hint_vs_align),
       ("svm_boundary_overlap", s_overlap), ("svm_fragmentation", s_fragment),
       ("svm_hint_out_of_range", s_out_of_range), ("svm_remap_refused", s_remap)]


# ---------------------------------------------------------- level workloads
def worker(path, wid, args, barrier, out, deadline):
    rnd = random.Random(1000 + wid)
    res = {"wid": wid, "ops": 0, "err": "", "start": 0.0, "end": 0.0}
    cl = None
    try:
        cl = Client(path)
        barrier.wait(30)
        res["start"] = time.monotonic()
        tag = (wid * 31 + 1) & 0xff
        n = 0
        while time.monotonic() < deadline and n < args.iterations:
            size = rnd.choice([PAGE, 65536, 256 << 10, 1 << 20, 4 << 20])
            e, a = cl.obj_alloc(size)
            if e == errno.ENOMEM:
                res["enomem"] = res.get("enomem", 0) + 1
                time.sleep(0.01)
                continue
            if e:
                res["err"] = "iteration %d alloc errno=%s" % (n, en(e))
                break
            m, e = cl.map_id(a.id, size)
            if m is None:
                res["err"] = "iteration %d mmap errno=%s" % (n, en(e))
                break
            d = bytes(bytearray([tag])) * 4096
            mem_write(m, d)
            mem_write(m + size - 4096, d)
            time.sleep(0)
            if mem_read(m, 4096) != d or mem_read(m + size - 4096, 4096) != d:
                res["err"] = "iteration %d data of worker %d corrupted" % (n, wid)
                break
            cl.unmap(m, size)
            e = cl.obj_free(a.id)
            if e:
                res["err"] = "iteration %d free errno=%s" % (n, en(e))
                break
            n += 1
            res["ops"] = n
        res["end"] = time.monotonic()
    except Exception as x:
        res["err"] = "%s: %s" % (type(x).__name__, x)
        res["end"] = time.monotonic()
    finally:
        if cl is not None:
            cl.close()
        out.append(res)


def mode_concurrency(path, args, rn):
    n = max(2, min(args.workers or (os.cpu_count() or 2), 16))
    emit("INFO", "workers=%d iterations/worker<=%d duration<=%ss" % (n, args.iterations, args.duration))
    barrier = threading.Barrier(n)
    out, ths = [], []
    deadline = time.monotonic() + args.duration + 5
    for w in range(n):
        t = threading.Thread(target=worker, args=(path, w, args, barrier, out, deadline))
        t.start()
        ths.append(t)
    for t in ths:
        t.join()
    out.sort(key=lambda r: r["wid"])
    for r in out:
        emit("INFO", "worker=%(wid)d ops=%(ops)d start=%(start).4f end=%(end).4f enomem=%(enomem)d err=%(err)s" % dict(r, enomem=r.get("enomem", 0)))

    def case_alloc(cl):
        bad = [r for r in out if r["err"]]
        need(len(out) == n and not bad, "; ".join("worker %d: %s" % (r["wid"], r["err"]) for r in bad) or "missing worker results")
        need(all(r["ops"] > 0 for r in out), "a worker completed no cycle")
        return "%d workers, %d alloc/map/verify/free cycles" % (n, sum(r["ops"] for r in out))

    def case_overlap(cl):
        lo = max(r["start"] for r in out)
        hi = min(r["end"] for r in out)
        span = max(r["end"] for r in out) - min(r["start"] for r in out)
        # Workers leave the start barrier together; a worker may then end
        # early (iteration cap, ENOMEM back-off). Overlap is proven when every
        # worker was inside a cycle at the same moment (window non-empty); the
        # ratio is logged, not gated, so scheduling luck cannot fail it.
        emit("INFO", "overlap window %.4f s of %.4f s span (%.0f%%)" % (hi - lo, span, 100.0 * (hi - lo) / span if span > 0 else 0.0))
        need(hi > lo, "no common window: latest start %.4f >= earliest end %.4f, workers never ran together" % (lo, hi))
        return "common window %.3f s across %d workers" % (hi - lo, n)

    def case_race_free(cl):
        c = Client(path)
        try:
            a = alloc_ok(c, PAGE)
            res, bar = [], threading.Barrier(n)

            def freer():
                bar.wait(10)
                res.append(c.obj_free(a.id))
            ts = [threading.Thread(target=freer) for _ in range(n)]
            for t in ts:
                t.start()
            for t in ts:
                t.join()
            ok = [r for r in res if r == 0]
            need(len(ok) == 1, "%d of %d concurrent frees of one id succeeded (errnos %s), expected exactly 1" % (len(ok), n, sorted(en(r) for r in res)))
            need(all(r in REFUSED for r in res if r), "losers errno %s" % sorted(en(r) for r in res))
            return "exactly one of %d racing frees succeeded" % n
        finally:
            c.close()
    rn.run("concurrent_alloc_map_verify_free", case_alloc)
    rn.run("concurrent_workers_overlap", case_overlap)
    rn.run("concurrent_free_same_id_race", case_race_free)

    def case_isolation(cl):
        # KGSL keeps object ids in per-process (tgid) private data, so two
        # fds of one process share one id space. Isolation holds between
        # processes: a forked child opens its own fd and tries to free the id.
        c1 = Client(path)
        try:
            a = alloc_ok(c1, PAGE)
            rd, wr = os.pipe()
            pid = os.fork()
            if pid == 0:
                code = 254
                try:
                    os.close(rd)
                    c2 = Client(path)
                    code = min(c2.obj_free(a.id), 253)
                    c2.close()
                except BaseException:
                    code = 254
                os.write(wr, bytes(bytearray([code])))
                os._exit(0)
            os.close(wr)
            data = os.read(rd, 1)
            os.close(rd)
            os.waitpid(pid, 0)
            need(len(data) == 1 and bytearray(data)[0] != 254, "child process did not report a result")
            e = bytearray(data)[0]
            if e == 0:
                raise Fail("another process freed an object id=%d owned by this process" % a.id)
            e2, _ = c1.obj_info(a.id)
            need(e2 == 0, "owner lost object id=%d after foreign free attempt errno=%s" % (a.id, en(e2)))
            return "foreign-process free refused=%s; owner info still OK" % en(e)
        finally:
            c1.close()
    rn.run("fd_isolation_foreign_free", case_isolation)


def memstat():
    with open("/proc/meminfo") as f:
        t = f.read()
    m = re.search(r"MemAvailable:\s+(\d+)", t)
    u = re.search(r"SUnreclaim:\s+(\d+)", t)
    return int(m.group(1)) if m else 0, int(u.group(1)) if u else 0


KGSL_POOL_SIZE = "/sys/kernel/debug/kgsl/mempools/pool_size"


def pool_kb():
    """Pages held in the KGSL page pools (kgsl_pool_size_total), in kB, or
    None when debugfs is not readable. kgsl_pool_free_page() keeps freed
    pages there instead of returning them, so they leave MemAvailable."""
    try:
        with open(KGSL_POOL_SIZE) as f:
            return int(f.read().strip()) * PAGE // 1024
    except (OSError, ValueError):
        return None


def mode_stability(path, args, rn):
    t0 = time.monotonic()
    state = {"first": "", "n": 0}
    stop = {"why": ""}

    def case(cl):
        sizes = [PAGE, 8192, 65536, 262144, 1 << 20, 4 << 20]
        mem0, slab0 = memstat()
        pool0 = pool_kb()
        fds0, thr0 = rn.guard.nfds(), threading.active_count()
        enomem = 0
        it = -1
        for it in range(args.iterations):
            if args.duration and time.monotonic() - t0 > args.duration:
                stop["why"] = "duration %.0fs" % args.duration
                break
            if args.budget and time.monotonic() - t0 > args.budget:
                stop["why"] = "budget %.0fs" % args.budget
                emit("INFO", "stability budget %.0fs reached at iteration %d, stopping the run" % (args.budget, it))
                break
            size = sizes[it % len(sizes)]
            e, a = cl.obj_alloc(size)
            if e == errno.ENOMEM:
                enomem += 1
                time.sleep(0.01)
                continue
            need(e == 0, "iteration %d alloc size=%d errno=%s" % (it, size, en(e)))
            if it % 10 == 0:
                m, e = cl.map_id(a.id, size)
                need(m is not None, "iteration %d mmap errno=%s" % (it, en(e)))
                mem_write(m, pattern(4096, it & 0xff))
                need(mem_read(m, 4096) == pattern(4096, it & 0xff), "iteration %d data mismatch" % it)
                cl.unmap(m, size)
            need(cl.obj_free(a.id) == 0, "iteration %d free failed" % it)
            e = cl.obj_free(a.id)
            need(e in REFUSED, "iteration %d double free returned %s" % (it, en(e)))
            state["n"] += 1
            if it % 1000 == 999:
                emit("INFO", "iteration=%d fds=%d" % (it + 1, rn.guard.nfds()))
        tried = it + 1
        emit("INFO", "cycles done=%d attempted=%d enomem=%d" % (state["n"], tried, enomem))
        if state["n"] == 0:
            raise Skip("no alloc/free cycle completed (%d ENOMEM of %d attempts): stability not exercised" % (enomem, tried))
        min_cycles = min(args.iterations, 100)
        if stop["why"] and state["n"] < min_cycles:
            raise Skip("run stopped by %s after %d of %d requested alloc/free cycles (minimum %d): stability not exercised" % (
                stop["why"], state["n"], args.iterations, min_cycles))
        if stop["why"]:
            emit("WARN", "run stopped by %s after %d of %d requested cycles" % (stop["why"], state["n"], args.iterations))
        need(state["n"] * 2 >= tried, "only %d of %d iterations completed (%d ENOMEM), under 50%%" % (state["n"], tried, enomem))
        a = alloc_ok(cl, PAGE)
        need(cl.obj_free(a.id) == 0, "driver unresponsive after run")
        time.sleep(1)
        mem1, slab1 = memstat()
        pool1 = pool_kb()
        fds1, thr1 = rn.guard.nfds(), threading.active_count()
        if pool0 is None or pool1 is None:
            pool_growth = 0
            pool_note = "KGSL pool size unreadable (%s), raw MemAvailable drop used" % KGSL_POOL_SIZE
        else:
            pool_growth = pool1 - pool0
            pool_note = "KGSL page pool start=%d end=%d growth=%d kB (%s)" % (pool0, pool1, pool_growth, KGSL_POOL_SIZE)
        # MemAvailable is system-wide and also drops by the pages KGSL keeps in
        # its pool: logged only. The leak gates are the per-process KGSL
        # counters (Guard), SUnreclaim, fds and threads.
        emit("INFO", "MemAvailable_kB start=%d end=%d drop=%d (logged, not gated); %s; drop outside the pool=%d; SUnreclaim_kB start=%d end=%d growth=%d; fds %d->%d threads %d->%d; bound=%d kB" % (
            mem0, mem1, mem0 - mem1, pool_note, mem0 - mem1 - max(pool_growth, 0), slab0, slab1, slab1 - slab0, fds0, fds1, thr0, thr1, args.max_mem_drop_kb))
        need(slab1 - slab0 <= args.max_mem_drop_kb, "SUnreclaim grew %d kB over %d cycles (bound %d kB)" % (slab1 - slab0, state["n"], args.max_mem_drop_kb))
        need(fds1 == fds0, "open fds changed %d -> %d" % (fds0, fds1))
        need(thr1 == thr0, "thread count changed %d -> %d" % (thr0, thr1))
        return "%d alloc/free(+double free) cycles, elapsed %.1fs" % (state["n"], time.monotonic() - t0)
    rn.run("alloc_free_cycles_counters_baseline", case)


def median(v):
    s = sorted(v)
    n = len(s)
    return s[n // 2] if n % 2 else (s[n // 2 - 1] + s[n // 2]) / 2.0


def mode_kpi(path, args, rn):
    sizes = [PAGE, 65536, 1 << 20, 16 << 20, 64 << 20]
    kt0 = time.monotonic()

    def case(cl):
        rows, skipped, missed, trimmed = [], [], [], []
        min_samples = max(3, (args.samples + 1) // 2)
        for size in sizes:
            al, mp, fr, tot = [], [], [], []
            for k in range(args.warmup + args.samples):
                if args.budget and time.monotonic() - kt0 > args.budget and k >= args.warmup + min_samples:
                    trimmed.append("%d:%d/%d" % (size, k - args.warmup, args.samples))
                    break
                t0 = time.perf_counter()
                e, a = cl.obj_alloc(size)
                t1 = time.perf_counter()
                if e == errno.ENOMEM:
                    skipped.append(size)
                    break
                need(e == 0, "size=%d alloc errno=%s" % (size, en(e)))
                m, e = cl.map_id(a.id, size)
                t2 = time.perf_counter()
                need(m is not None, "size=%d mmap errno=%s" % (size, en(e)))
                mem_write(m, b"\x5a" * 64)
                need(mem_read(m, 64) == b"\x5a" * 64, "size=%d readback mismatch" % size)
                cl.unmap(m, size)
                t3 = time.perf_counter()
                need(cl.obj_free(a.id) == 0, "size=%d free failed" % size)
                t4 = time.perf_counter()
                if k >= args.warmup:
                    al.append((t1 - t0) * 1e6)
                    mp.append((t2 - t1) * 1e6)
                    fr.append((t4 - t3) * 1e6)
                    tot.append((t2 - t0) * 1e6)
            if not tot:
                need(not (args.budget and time.monotonic() - kt0 > args.budget),
                     "size=%d: time budget %.0fs used up before %d samples after warm-up (elapsed %.0fs), measurement invalid" % (size, args.budget, min_samples, time.monotonic() - kt0))
                continue
            for metric, v in (("alloc", al), ("map", mp), ("alloc_map", tot), ("unmap_free", fr)):
                emit("KPI", size, metric, "%.1f" % median(v), "%.1f" % min(v), "%.1f" % max(v), "us", len(v))
            if args.max_median_us and median(tot) > args.max_median_us:
                missed.append("size=%d alloc+map median %.1f us exceeds goal %.1f us" % (size, median(tot), args.max_median_us))
            if trimmed and trimmed[-1].startswith("%d:" % size):
                emit("WARN", "size=%d trimmed by budget %.0fs: %d of %d requested samples" % (size, args.budget, len(tot), args.samples))
            rows.append("%d:%.0fus(n=%d)" % (size, median(tot), len(tot)))
        need(not missed, "; ".join(missed))
        need(rows, "no size could be measured (all ENOMEM)")
        if trimmed:
            emit("INFO", "budget %.0fs reached, samples per size taken/requested: %s" % (args.budget, " ".join(trimmed)))
        return "alloc+map median per size: %s%s" % (" ".join(rows), ("; ENOMEM sizes %s" % skipped) if skipped else "")
    rn.run("alloc_map_latency", case)


def selftest():
    bad = []
    for st, want in EXPECTED_SIZES.items():
        if ctypes.sizeof(st) != want:
            bad.append("%s=%d want %d" % (st.__name__, ctypes.sizeof(st), want))
    exp = {"GPUMEM_ALLOC": 0xc018092f, "GPUOBJ_ALLOC": 0xc0300945, "GPUOBJ_FREE": 0x40200946,
           "GPUOBJ_INFO": 0xc0300947, "GPUOBJ_SET_INFO": 0x4020094c, "GPUMEM_ALLOC_ID": 0xc0300934,
           "GPUMEM_GET_INFO": 0xc0480936}
    got = {"GPUMEM_ALLOC": IOCTL_GPUMEM_ALLOC, "GPUOBJ_ALLOC": IOCTL_GPUOBJ_ALLOC,
           "GPUOBJ_FREE": IOCTL_GPUOBJ_FREE, "GPUOBJ_INFO": IOCTL_GPUOBJ_INFO,
           "GPUOBJ_SET_INFO": IOCTL_GPUOBJ_SET_INFO, "GPUMEM_ALLOC_ID": IOCTL_GPUMEM_ALLOC_ID,
           "GPUMEM_GET_INFO": IOCTL_GPUMEM_GET_INFO}
    for k in exp:
        if exp[k] != got[k]:
            bad.append("%s %#x want %#x" % (k, got[k], exp[k]))
    return bad


def main():
    ap = argparse.ArgumentParser(description="KGSL memory UAPI client")
    ap.add_argument("--mode", choices=["probe", "memory", "svm", "concurrency", "stability", "kpi"])
    ap.add_argument("--device", default="/dev/kgsl-3d0")
    ap.add_argument("--iterations", type=int, default=10000)
    ap.add_argument("--duration", type=float, default=0)
    ap.add_argument("--workers", type=int, default=0)
    ap.add_argument("--samples", type=int, default=20)
    ap.add_argument("--warmup", type=int, default=3)
    ap.add_argument("--budget", type=float, default=0)
    ap.add_argument("--max-mem-drop-kb", type=int, default=65536)
    ap.add_argument("--max-median-us", type=float, default=0)
    ap.add_argument("--selftest", action="store_true")
    args = ap.parse_args()
    if args.selftest:
        bad = selftest()
        for b in bad:
            emit("INFO", "layout mismatch " + b)
        emit("RESULT", "FAIL" if bad else "PASS", "layout %s" % KGSL_CLIENT_LAYOUT)
        return 1 if bad else 0
    if not args.mode:
        ap.error("--mode is required")
    if sys.maxsize <= 2 ** 32:
        emit("RESULT", "SKIP", "client layout %s needs a 64-bit LP64 userspace" % KGSL_CLIENT_LAYOUT)
        return 2
    bad = selftest()
    if bad:
        for b in bad:
            emit("INFO", "layout mismatch " + b)
        emit("RESULT", "FAIL", "client struct layout %s mismatch: %d entries" % (KGSL_CLIENT_LAYOUT, len(bad)))
        return 1
    # step lines show where a client blocked in the kernel stopped
    emit("INFO", "step open %s" % args.device)
    try:
        cl = Client(args.device)
    except OSError as x:
        if x.errno in (errno.ENOENT, errno.ENXIO):
            emit("RESULT", "SKIP", "cannot open %s: %s" % (args.device, x))
            return 2
        emit("RESULT", "FAIL", "cannot open present %s: errno=%s %s" % (args.device, x.errno, x))
        return 1
    emit("INFO", "step KGSL_PROP_VERSION")
    e, v = cl.getprop_version()
    if e:
        emit("RESULT", "FAIL", "KGSL_PROP_VERSION on opened %s errno=%s, interface layout %s unproven" % (args.device, en(e), KGSL_CLIENT_LAYOUT))
        return 1
    emit("INFO", "kgsl drv=%d.%d dev=%d.%d client=%s page=%d pid=%d" % (
        v.drv_major, v.drv_minor, v.dev_major, v.dev_minor, KGSL_CLIENT_LAYOUT, PAGE, os.getpid()))
    if v.drv_major < MIN_DRV_MAJOR:
        emit("RESULT", "SKIP", "KGSL UAPI version %d.%d older than client layouts (need >= %d)" % (v.drv_major, v.drv_minor, MIN_DRV_MAJOR))
        return 2
    if args.mode == "probe":
        emit("INFO", "step GPUOBJ_ALLOC 4096")
        e, a = cl.obj_alloc(PAGE)
        if e:
            emit("RESULT", "FAIL", "readiness: GPUOBJ_ALLOC 4096 errno=%s" % en(e))
            return 1
        e = cl.obj_free(a.id)
        cl.close()
        if e:
            emit("RESULT", "FAIL", "readiness: GPUOBJ_FREE errno=%s" % en(e))
            return 1
        emit("RESULT", "PASS", "readiness: open, version, alloc and free returned")
        return 0
    guard = Guard()
    emit("INFO", "guard: proc dir %s counters=%s fds=%d" % (
        guard.dir, "unavailable" if guard.base is None else len(guard.base), guard.fds))
    rn = Runner(cl, guard)
    if args.mode == "memory":
        for c in FUNCTIONAL:
            rn.run(c[0], c[1], *c[2:])
    elif args.mode == "svm":
        for c in SVM:
            rn.run(c[0], c[1], *c[2:])
    elif args.mode == "concurrency":
        mode_concurrency(args.device, args, rn)
    elif args.mode == "stability":
        mode_stability(args.device, args, rn)
    else:
        mode_kpi(args.device, args, rn)
    emit("INFO", "expected-klog svm_ebusy=%d pid=%d" % (cl.svm_ebusy, os.getpid()))
    if cl.secure_warn:
        emit("INFO", "expected-klog secure_warn=1 pid=%d" % os.getpid())
    cl.close()
    c = rn.counts
    st = "FAIL" if c["FAIL"] else ("PASS" if c["PASS"] else "SKIP")
    emit("RESULT", st, "pass=%d fail=%d skip=%d" % (c["PASS"], c["FAIL"], c["SKIP"]))
    return 1 if c["FAIL"] else (0 if c["PASS"] else 2)


if __name__ == "__main__":
    sys.exit(main())
