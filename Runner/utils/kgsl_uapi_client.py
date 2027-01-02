#!/usr/bin/env python3
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

"""Exercise the KGSL user-memory import UAPI on /dev/kgsl-3d0.

Struct layouts and ioctl numbers follow the public kgsl-dkms msm_kgsl.h for a
64-bit userspace (CLIENT_LAYOUT below). Each invocation runs one case in its
own process and prints one line:  CASE<TAB>name<TAB>PASS|FAIL|SKIP<TAB>reason
Detail lines start with "  ".
"""

import ctypes
import errno
import fcntl
import mmap
import os
import struct
import sys
import threading
import time

CLIENT_LAYOUT = "msm_kgsl.h 64-bit, KGSL_IOC_TYPE 0x09"
DEVICE = "/dev/kgsl-3d0"
PROC_DIR = "/sys/class/kgsl/kgsl/proc"
PAGE = mmap.PAGESIZE

IOC_WRITE = 1
IOC_READ = 2


# ioc(direction, number, size)
# Returns the Linux ioctl request number for KGSL_IOC_TYPE.
def ioc(direction, number, size):
    return (direction << 30) | (size << 16) | (0x09 << 8) | number


MAP_FMT = "<i4xQQQQII"
IMPORT_FMT = "<QQQII"
INFO_FMT = "<QQQQQI4x"
FREEID_FMT = "<II"
FREE_FMT = "<Q"
PROP_FMT = "<I4xQQ"
IOCTL_MAP_USER_MEM = ioc(IOC_READ | IOC_WRITE, 0x15, struct.calcsize(MAP_FMT))
IOCTL_SHAREDMEM_FREE = ioc(IOC_WRITE, 0x21, struct.calcsize(FREE_FMT))
IOCTL_GPUMEM_FREE_ID = ioc(IOC_READ | IOC_WRITE, 0x35, struct.calcsize(FREEID_FMT))
IOCTL_GPUOBJ_INFO = ioc(IOC_READ | IOC_WRITE, 0x47, struct.calcsize(INFO_FMT))
IOCTL_GPUOBJ_IMPORT = ioc(IOC_READ | IOC_WRITE, 0x48, struct.calcsize(IMPORT_FMT))
IOCTL_GETPROPERTY = ioc(IOC_READ | IOC_WRITE, 0x02, struct.calcsize(PROP_FMT))
PROP_VERSION = 0x8
TYPE_ADDR = 2
TYPE_DMABUF = 3
FLAG_GPUREADONLY = 0x01000000
ALIGN_SHIFT = 16
# Kernel-internal ENOTSUPP (include/linux/errno.h) is what kgsl returns to
# userspace for an unsupported memory type; observed as errno 524 on target.
ENOTSUPP = 524
REFUSE_ERRNOS = (errno.EINVAL, errno.EFAULT, errno.ENOMEM, errno.EBADF,
                 errno.EPERM, errno.EACCES, errno.EOPNOTSUPP, errno.ENOENT,
                 ENOTSUPP)

LIBC = ctypes.CDLL(None, use_errno=True)
LIBC.mprotect.argtypes = [ctypes.c_void_p, ctypes.c_size_t, ctypes.c_int]
LIBC.mmap.restype = ctypes.c_void_p
LIBC.mmap.argtypes = [ctypes.c_void_p, ctypes.c_size_t, ctypes.c_int,
                      ctypes.c_int, ctypes.c_int, ctypes.c_long]
LIBC.munmap.argtypes = [ctypes.c_void_p, ctypes.c_size_t]
LIBC.mremap.restype = ctypes.c_void_p
LIBC.mremap.argtypes = [ctypes.c_void_p, ctypes.c_size_t, ctypes.c_size_t,
                        ctypes.c_int]


class CaseResult(Exception):
    def __init__(self, status, reason):
        Exception.__init__(self, reason)
        self.status = status
        self.reason = reason


# fail(reason) / skip(reason)
# Abort the current case with that verdict.
def fail(reason):
    raise CaseResult("FAIL", reason)


def skip(reason):
    raise CaseResult("SKIP", reason)


# detail(text)
# Print one console evidence line.
def detail(text):
    print("  " + text, flush=True)


# raw_ioctl(fd, request, packed)
# Returns (0, bytes) or (errno, None). Never raises on ioctl failure.
def raw_ioctl(fd, request, packed):
    buf = bytearray(packed)
    try:
        fcntl.ioctl(fd, request, buf, True)
    except OSError as exc:
        return exc.errno, None
    return 0, bytes(buf)


# anon_map(length, prot)
# Returns the address of a fresh anonymous private mapping.
def anon_map(length, prot):
    addr = LIBC.mmap(None, length, prot, 0x22, -1, 0)
    if addr in (None, ctypes.c_void_p(-1).value):
        fail("mmap length=%d prot=%d failed errno=%d" % (length, prot, ctypes.get_errno()))
    return addr


# fill(addr, length, seed) / digest(addr, length)
# Write or read back a deterministic pattern through ctypes.
def fill(addr, length, seed):
    # Same bytes as (seed + i) & 0xFF, built from a rotated 256-byte pattern:
    # the per-byte generator cost 0.5 s per MiB on the 4xA53 qrb2210-rb1 and
    # dominated the stability loop.
    base = bytes(range(256))
    rot = seed & 0xFF
    pat = base[rot:] + base[:rot]
    data = (pat * (length // 256 + 1))[:length]
    ctypes.memmove(addr, data, length)
    return data


def read_mem(addr, length):
    return ctypes.string_at(addr, length)


class Session:
    def __init__(self):
        self.base_fds = len(os.listdir("/proc/self/fd"))
        self.fd = os.open(DEVICE, os.O_RDWR)
        self.pdir = os.path.join(PROC_DIR, str(os.getpid()))
        self.live = []

    # counters() -> dict of live numeric values under the per-process sysfs dir.
    # Files named *_max (user_max, kernel_max) are driver high-water marks that
    # legitimately stay raised after every allocation is freed, so they are not
    # a leak signal; the live counters (user, kernel, gpumem_*, imported_mem,
    # memtype/*) are compared.
    def counters(self):
        out = {}
        if not os.path.isdir(self.pdir):
            return out
        for root, _dirs, files in os.walk(self.pdir):
            for name in files:
                path = os.path.join(root, name)
                try:
                    with open(path) as handle:
                        text = handle.read().strip().split()
                    if name.endswith("_max"):
                        continue
                    if text and text[0].isdigit():
                        out[os.path.relpath(path, self.pdir)] = int(text[0])
                except (OSError, ValueError):
                    pass
        return out

    # version() -> (drv_major, drv_minor, dev_major, dev_minor)
    def version(self):
        buf = ctypes.create_string_buffer(16)
        req = struct.pack(PROP_FMT, PROP_VERSION, ctypes.addressof(buf), 16)
        err, _ = raw_ioctl(self.fd, IOCTL_GETPROPERTY, req)
        if err:
            return None, err
        return struct.unpack("<4I", buf.raw), 0

    # gpuobj_import(type, priv_struct, flags, priv_len=None) -> (errno, id)
    def gpuobj_import(self, mtype, priv, flags=0, priv_len=None, priv_ptr=None):
        buf = ctypes.create_string_buffer(priv, len(priv))
        ptr = ctypes.addressof(buf) if priv_ptr is None else priv_ptr
        plen = len(priv) if priv_len is None else priv_len
        req = struct.pack(IMPORT_FMT, ptr, plen, flags, mtype, 0)
        err, out = raw_ioctl(self.fd, IOCTL_GPUOBJ_IMPORT, req)
        if err:
            return err, 0
        mem_id = struct.unpack(IMPORT_FMT, out)[4]
        self.live.append(mem_id)
        return 0, mem_id

    def import_addr(self, addr, length, flags=0):
        return self.gpuobj_import(TYPE_ADDR, struct.pack("<Q", addr), flags, priv_len=length)

    # info(id) -> dict
    def info(self, mem_id):
        req = struct.pack(INFO_FMT, 0, 0, 0, 0, 0, mem_id)
        err, out = raw_ioctl(self.fd, IOCTL_GPUOBJ_INFO, req)
        if err:
            fail("GPUOBJ_INFO id=%d errno=%d(%s)" % (mem_id, err, errno.errorcode.get(err, "?")))
        gpuaddr, flags, size, va_len, va_addr, _ = struct.unpack(INFO_FMT, out)
        return {"gpuaddr": gpuaddr, "flags": flags, "size": size, "va_len": va_len}

    def free_id(self, mem_id):
        err, _ = raw_ioctl(self.fd, IOCTL_GPUMEM_FREE_ID, struct.pack(FREEID_FMT, mem_id, 0))
        if mem_id in self.live:
            self.live.remove(mem_id)
        return err

    # close() frees leftovers, closes the fd and returns leak findings.
    def close(self):
        for mem_id in list(self.live):
            self.free_id(mem_id)
        os.close(self.fd)
        return len(os.listdir("/proc/self/fd")) - self.base_fds


# expect_refused(label, errno_value)
# An illegal import must fail with a plausible errno.
def expect_refused(label, err, mem_id=0):
    name = errno.errorcode.get(err, "?")
    detail("%s -> errno=%d(%s) id=%d" % (label, err, name, mem_id))
    if err == 0:
        fail("%s was accepted (id=%d), the driver must refuse it" % (label, mem_id))
    if err not in REFUSE_ERRNOS:
        fail("%s refused with unexpected errno=%d(%s)" % (label, err, name))


def case_version(sess):
    ver, err = sess.version()
    if ver is None:
        skip("KGSL_PROP_VERSION query failed errno=%d, struct layouts %s unverifiable" % (err, CLIENT_LAYOUT))
    detail("KGSL version drv=%d.%d dev=%d.%d client layout=%s" % (ver + (CLIENT_LAYOUT,)))
    # The GPUOBJ ioctls must exist: an empty import is refused by argument
    # checks (EINVAL family), not by a missing ioctl (ENOTTY).
    err, mem_id = sess.gpuobj_import(TYPE_ADDR, struct.pack("<Q", 0), 0, priv_len=0)
    detail("probe GPUOBJ_IMPORT zero -> errno=%d id=%d" % (err, mem_id))
    if err == errno.ENOTTY:
        skip("IOCTL_KGSL_GPUOBJ_IMPORT not implemented (ENOTTY), UAPI older than client layout")
    return "version %d.%d probe errno=%d" % (ver[0], ver[1], err)


def case_map_user_mem(sess):
    length = 16 * PAGE
    addr = anon_map(length, mmap.PROT_READ | mmap.PROT_WRITE)
    data = fill(addr, length, 3)
    req = struct.pack(MAP_FMT, -1, 0, length, 0, addr, TYPE_ADDR, 0)
    err, out = raw_ioctl(sess.fd, IOCTL_MAP_USER_MEM, req)
    if err in (errno.ENOTTY, errno.EOPNOTSUPP):
        skip("legacy IOCTL_KGSL_MAP_USER_MEM not supported errno=%d" % err)
    if err:
        fail("MAP_USER_MEM of RW anonymous range failed errno=%d(%s)" % (err, errno.errorcode.get(err, "?")))
    gpuaddr = struct.unpack(MAP_FMT, out)[1]
    detail("MAP_USER_MEM len=%d hostptr=0x%x gpuaddr=0x%x" % (length, addr, gpuaddr))
    ferr, _ = raw_ioctl(sess.fd, IOCTL_SHAREDMEM_FREE, struct.pack(FREE_FMT, gpuaddr))
    if gpuaddr == 0:
        fail("MAP_USER_MEM returned gpuaddr 0")
    if ferr:
        fail("SHAREDMEM_FREE gpuaddr=0x%x errno=%d" % (gpuaddr, ferr))
    if read_mem(addr, length) != data:
        fail("host data changed across MAP_USER_MEM map/free")
    return "legacy userptr mapped gpuaddr=0x%x, freed, data intact" % gpuaddr


def case_map_user_mem_invalid(sess):
    probes = []
    probes.append(("NULL hostptr", struct.pack(MAP_FMT, -1, 0, PAGE, 0, 0, TYPE_ADDR, 0)))
    addr = anon_map(PAGE, mmap.PROT_READ | mmap.PROT_WRITE)
    probes.append(("zero length", struct.pack(MAP_FMT, -1, 0, 0, 0, addr, TYPE_ADDR, 0)))
    probes.append(("offset beyond length", struct.pack(MAP_FMT, -1, 0, PAGE, 8 * PAGE, addr, TYPE_ADDR, 0)))
    probes.append(("size overflow", struct.pack(MAP_FMT, -1, 0, (1 << 64) - PAGE, 0, addr, TYPE_ADDR, 0)))
    probes.append(("invalid memtype", struct.pack(MAP_FMT, -1, 0, PAGE, 0, addr, 99, 0)))
    for label, req in probes:
        err, _ = raw_ioctl(sess.fd, IOCTL_MAP_USER_MEM, req)
        if err in (errno.ENOTTY,):
            skip("legacy IOCTL_KGSL_MAP_USER_MEM not supported errno=%d" % err)
        expect_refused("MAP_USER_MEM " + label, err)
    return "%d illegal legacy requests refused" % len(probes)


def case_import_rw(sess):
    length = 16 * PAGE
    addr = anon_map(length, mmap.PROT_READ | mmap.PROT_WRITE)
    data = fill(addr, length, 11)
    err, mem_id = sess.import_addr(addr, length)
    if err:
        fail("GPUOBJ_IMPORT ADDR of RW range refused errno=%d(%s)" % (err, errno.errorcode.get(err, "?")))
    info = sess.info(mem_id)
    detail("import id=%d info=%s" % (mem_id, info))
    if mem_id == 0 or info["gpuaddr"] == 0:
        fail("import returned id=%d gpuaddr=0x%x" % (mem_id, info["gpuaddr"]))
    if info["size"] < length:
        fail("info size=%d smaller than imported length=%d" % (info["size"], length))
    if info["flags"] & FLAG_GPUREADONLY:
        fail("RW import reported GPUREADONLY flags=0x%x" % info["flags"])
    ferr = sess.free_id(mem_id)
    if ferr:
        fail("GPUMEM_FREE_ID id=%d errno=%d" % (mem_id, ferr))
    if sess.info_errno(mem_id) == 0:
        fail("info on freed id=%d still succeeds" % mem_id)
    if read_mem(addr, length) != data:
        fail("host data changed across import/free")
    return "RW import id=%d gpuaddr=0x%x size=%d, freed, data intact" % (mem_id, info["gpuaddr"], info["size"])


def info_errno(self, mem_id):
    req = struct.pack(INFO_FMT, 0, 0, 0, 0, 0, mem_id)
    return raw_ioctl(self.fd, IOCTL_GPUOBJ_INFO, req)[0]


Session.info_errno = info_errno


def case_import_prot(sess):
    length = 4 * PAGE
    rows = []
    for label, prot in (("PROT_NONE", 0), ("PROT_READ", mmap.PROT_READ),
                        ("PROT_WRITE", mmap.PROT_WRITE),
                        ("PROT_EXEC", mmap.PROT_EXEC),
                        ("PROT_READ|PROT_WRITE", mmap.PROT_READ | mmap.PROT_WRITE)):
        addr = anon_map(length, prot)
        err, mem_id = sess.import_addr(addr, length)
        flags = None
        if err == 0:
            flags = sess.info(mem_id)["flags"]
            sess.free_id(mem_id)
        rows.append((label, err, flags))
        detail("%-22s errno=%d(%s) info_flags=%s" % (label, err, errno.errorcode.get(err, "ok"),
                                                      "none" if flags is None else "0x%x" % flags))
        if prot == 0 and err == 0:
            fail("PROT_NONE range was imported, the driver must refuse it")
        if prot == (mmap.PROT_READ | mmap.PROT_WRITE) and err:
            fail("PROT_READ|PROT_WRITE range refused errno=%d" % err)
        if prot == mmap.PROT_READ and err == 0 and not flags & FLAG_GPUREADONLY:
            fail("read-only host pages imported without forced GPUREADONLY, flags=0x%x" % flags)
        if err and err not in REFUSE_ERRNOS:
            fail("%s refused with unexpected errno=%d" % (label, err))
    return "permission matrix checked: " + ", ".join(
        "%s=%s" % (r[0], "ok" if r[1] == 0 else "errno%d" % r[1]) for r in rows)


def case_import_invalid(sess):
    addr = anon_map(4 * PAGE, mmap.PROT_READ | mmap.PROT_WRITE)
    gone = anon_map(4 * PAGE, mmap.PROT_READ | mmap.PROT_WRITE)
    LIBC.munmap(gone, 4 * PAGE)
    ptr = struct.pack("<Q", addr)
    n = 0
    checks = [
        ("NULL user address", lambda: sess.gpuobj_import(TYPE_ADDR, struct.pack("<Q", 0), 0, priv_len=PAGE)),
        ("zero size", lambda: sess.gpuobj_import(TYPE_ADDR, ptr, 0, priv_len=0)),
        ("size overflow", lambda: sess.gpuobj_import(TYPE_ADDR, ptr, 0, priv_len=(1 << 64) - 1)),
        ("address+size wraps", lambda: sess.gpuobj_import(TYPE_ADDR, struct.pack("<Q", (1 << 64) - PAGE), 0, priv_len=4 * PAGE)),
        ("unmapped range", lambda: sess.gpuobj_import(TYPE_ADDR, struct.pack("<Q", gone), 0, priv_len=4 * PAGE)),
        ("kernel address", lambda: sess.gpuobj_import(TYPE_ADDR, struct.pack("<Q", 0xFFFF000000000000), 0, priv_len=PAGE)),
        ("invalid type", lambda: sess.gpuobj_import(99, ptr, 0, priv_len=PAGE)),
        ("priv pointer NULL", lambda: sess.gpuobj_import(TYPE_ADDR, ptr, 0, priv_len=PAGE, priv_ptr=0)),
        ("priv pointer bad", lambda: sess.gpuobj_import(TYPE_ADDR, ptr, 0, priv_len=PAGE, priv_ptr=1)),
        ("priv_len too small", lambda: sess.gpuobj_import(TYPE_ADDR, ptr, 0, priv_len=1)),
    ]
    for label, call in checks:
        err, mem_id = call()
        expect_refused("GPUOBJ_IMPORT " + label, err, mem_id)
        n += 1
    return "%d illegal import requests refused with a valid errno" % n


def case_import_split(sess):
    length = 8 * PAGE
    addr = anon_map(length, mmap.PROT_READ | mmap.PROT_WRITE)
    data = fill(addr, length, 29)
    err, mem_id = sess.import_addr(addr, length)
    if err:
        fail("import of RW range refused errno=%d" % err)
    before = sess.info(mem_id)
    if LIBC.mprotect(addr + 2 * PAGE, 2 * PAGE, mmap.PROT_READ) != 0:
        fail("mprotect failed errno=%d" % ctypes.get_errno())
    mid = sess.info(mem_id)
    new = LIBC.mremap(addr + 6 * PAGE, 2 * PAGE, 2 * PAGE, 3)
    detail("before=%s after_mprotect=%s mremap=%s" % (before, mid, hex(new) if new else new))
    after = sess.info(mem_id)
    if (mid["gpuaddr"], mid["size"]) != (before["gpuaddr"], before["size"]) or \
            (after["gpuaddr"], after["size"]) != (before["gpuaddr"], before["size"]):
        fail("GPU mapping changed after host mprotect/mremap before=%s mid=%s after=%s" % (before, mid, after))
    LIBC.mprotect(addr + 2 * PAGE, 2 * PAGE, mmap.PROT_READ | mmap.PROT_WRITE)
    sess.free_id(mem_id)
    return "gpuaddr=0x%x size=%d unchanged by mprotect split and remap" % (before["gpuaddr"], before["size"])


def heap_alloc(length):
    path = "/dev/dma_heap/system"
    if not os.path.exists(path):
        skip("%s absent" % path)
    hfd = os.open(path, os.O_RDWR)
    fmt = "=QIIQ"
    req = ioc(IOC_READ | IOC_WRITE, 0, struct.calcsize(fmt))
    req = (req & ~(0xFF << 8)) | (ord("H") << 8)
    buf = bytearray(struct.pack(fmt, length, 0, os.O_RDWR | os.O_CLOEXEC, 0))
    try:
        fcntl.ioctl(hfd, req, buf, True)
    except OSError as exc:
        skip("dma-heap allocation failed errno=%d" % exc.errno)
    finally:
        os.close(hfd)
    return struct.unpack(fmt, bytes(buf))[1]


def case_dmabuf(sess):
    length = 64 * 1024
    dfd = heap_alloc(length)
    try:
        mm = mmap.mmap(dfd, length)
        mm[:16] = b"kgslimport-01234"
        results = []
        for label, flags, align in (("default", 0, 0), ("align64K", 16 << ALIGN_SHIFT, 1 << 16),
                                    ("align1M", 20 << ALIGN_SHIFT, 1 << 20),
                                    ("readonly", FLAG_GPUREADONLY, 0)):
            err, mem_id = sess.gpuobj_import(TYPE_DMABUF, struct.pack("<i", dfd), flags)
            if err:
                fail("dma-buf import %s refused errno=%d(%s)" % (label, err, errno.errorcode.get(err, "?")))
            info = sess.info(mem_id)
            detail("%s id=%d info=%s" % (label, mem_id, info))
            if info["size"] < length:
                fail("%s size=%d < %d" % (label, info["size"], length))
            if align and info["gpuaddr"] % align:
                fail("%s gpuaddr=0x%x not aligned to 0x%x" % (label, info["gpuaddr"], align))
            if flags & FLAG_GPUREADONLY and not info["flags"] & FLAG_GPUREADONLY:
                fail("readonly dma-buf import lost GPUREADONLY, flags=0x%x" % info["flags"])
            if sess.free_id(mem_id):
                fail("free of %s import failed" % label)
            results.append(label)
        if bytes(mm[:16]) != b"kgslimport-01234":
            fail("dma-buf contents changed across import")
        mm.close()
    finally:
        os.close(dfd)
    return "dma-buf imports ok: " + ",".join(results)


def case_dmabuf_invalid(sess):
    nfd = os.open("/dev/null", os.O_RDONLY)
    try:
        checks = [("fd -1", -1), ("closed fd 9999", 9999), ("non-dma-buf fd (/dev/null)", nfd),
                  ("kgsl device fd", sess.fd)]
        for label, fd in checks:
            err, mem_id = sess.gpuobj_import(TYPE_DMABUF, struct.pack("<i", fd), 0)
            expect_refused("dma-buf import " + label, err, mem_id)
        err, mem_id = sess.gpuobj_import(TYPE_DMABUF, struct.pack("<i", nfd), 0, priv_len=1)
        expect_refused("dma-buf import short priv_len", err, mem_id)
    finally:
        os.close(nfd)
    return "%d invalid dma-buf imports refused" % (len(checks) + 1)


# meminfo_kb(key) -> int kB from /proc/meminfo, or -1.
def meminfo_kb(key):
    try:
        with open("/proc/meminfo") as handle:
            for line in handle:
                if line.startswith(key + ":"):
                    return int(line.split()[1])
    except (OSError, ValueError):
        pass
    return -1


def case_stability(sess, iterations):
    # A fresh anonymous range per iteration: a leaked page pin keeps the pages
    # of every unmapped range allocated, so a full leak is length*iterations.
    pages = 256
    length = pages * PAGE
    base_counters = sess.counters()
    threads0 = len(os.listdir("/proc/self/task"))
    fds0 = len(os.listdir("/proc/self/fd"))

    def one(i, report):
        addr = anon_map(length, mmap.PROT_READ | mmap.PROT_WRITE)
        data = fill(addr, length, 5 + i)
        err, mem_id = sess.import_addr(addr, length)
        if err:
            fail("iteration %d: import refused errno=%d(%s)" % (i, err, errno.errorcode.get(err, "?")))
        info = sess.info(mem_id)
        if info["gpuaddr"] == 0 or info["size"] < length:
            fail("iteration %d: bad info %s" % (i, info))
        ferr = sess.free_id(mem_id)
        if ferr:
            fail("iteration %d: free errno=%d" % (i, ferr))
        if read_mem(addr, length) != data:
            fail("iteration %d: host data changed across import/free" % i)
        LIBC.munmap(addr, length)
        cur = sess.counters()
        if report:
            detail("iter=%d id=%d gpuaddr=0x%x counters=%s" % (i, mem_id, info["gpuaddr"], cur))
        if cur != base_counters:
            fail("iteration %d: per-process counters %s differ from baseline %s" % (i, cur, base_counters))

    for i in range(min(5, iterations)):
        one(-1 - i, False)
    time.sleep(1)
    mem0 = meminfo_kb("MemAvailable")
    slab0 = meminfo_kb("SUnreclaim")
    for i in range(iterations):
        one(i, i % 50 == 0 or i == iterations - 1)
    time.sleep(1)
    fds1 = len(os.listdir("/proc/self/fd"))
    threads1 = len(os.listdir("/proc/self/task"))
    mem1 = meminfo_kb("MemAvailable")
    slab1 = meminfo_kb("SUnreclaim")
    leak_kb = length // 1024 * iterations
    # MemAvailable is system-wide: LAVA runs on lemans-evk, hamoa-iot-evk and
    # qcs9100-ride measured drops of 14.5-23.8 MB (7-12% of the 200 MB full
    # leak) with SUnreclaim flat, from background services. A leaked pin keeps
    # every page of each unmapped range, so a real leak approaches leak_kb.
    # Fixed noise ceiling (above the 23.8 MB measured) so a small ITERATIONS
    # cannot make the bound fall under background noise. When the full leak
    # cannot exceed the floor, MemAvailable carries no leak signal and is
    # informational only; fds, threads, counters and SUnreclaim still gate.
    noise_floor_kb = 32768
    mem_bound = max(leak_kb // 2, noise_floor_kb)
    mem_gated = leak_kb > 2 * noise_floor_kb
    detail("MemAvailable gate %s: bound=max(half of full leak %d kB, noise floor %d kB)=%d kB%s" %
           ("on" if mem_gated else "off", leak_kb // 2, noise_floor_kb, mem_bound,
            "" if mem_gated else " (full leak below twice the noise floor, raise ITERATIONS to gate)"))
    slab_bound = 2048
    detail("MemAvailable drop %d kB = %.1f%% of full leak, %.1f kB per iteration" %
           (mem0 - mem1, 100.0 * (mem0 - mem1) / max(leak_kb, 1), float(mem0 - mem1) / max(iterations, 1)))
    detail("fds %d->%d threads %d->%d" % (fds0, fds1, threads0, threads1))
    detail("MemAvailable %d->%d kB (drop bound %d, full leak %d), SUnreclaim %d->%d kB (growth bound %d)" %
           (mem0, mem1, mem_bound, leak_kb, slab0, slab1, slab_bound))
    if fds1 != fds0 or threads1 != threads0:
        fail("fd or thread count drifted: fds %d->%d threads %d->%d" % (fds0, fds1, threads0, threads1))
    if mem_gated and mem0 >= 0 and mem1 >= 0 and mem0 - mem1 > mem_bound:
        fail("MemAvailable fell %d kB (bound %d kB, full leak %d kB) over %d iterations, pinned pages are not released" %
             (mem0 - mem1, mem_bound, leak_kb, iterations))
    if slab0 >= 0 and slab1 >= 0 and slab1 - slab0 > slab_bound:
        fail("SUnreclaim grew %d kB (bound %d kB) over %d iterations" % (slab1 - slab0, slab_bound, iterations))
    return "%d import/free iterations of fresh %d KiB ranges, counters, fds, threads, MemAvailable and SUnreclaim at baseline" % (iterations, length // 1024)


def case_concurrent(sess, workers):
    length = 16 * PAGE
    addr = anon_map(length, mmap.PROT_READ | mmap.PROT_WRITE)
    data = fill(addr, length, 9)
    rounds = 50
    barrier = threading.Barrier(workers)
    lock = threading.Lock()
    stats = {}
    problems = []

    def worker(idx):
        # Each worker owns its own kgsl fd (its own Session).
        ids = set()
        try:
            wsess = Session()
        except OSError as exc:
            with lock:
                problems.append("worker %d cannot open %s errno=%s" % (idx, DEVICE, exc.errno))
            barrier.abort()
            return
        try:
            worker_body(idx, wsess, ids)
        finally:
            wsess.close()

    def worker_body(idx, ws, ids):
        try:
            barrier.wait(timeout=30)
            start = time.monotonic()
            for _ in range(rounds):
                err, mem_id = ws.import_addr(addr, length)
                if err:
                    with lock:
                        problems.append("worker %d import errno=%d(%s)" % (idx, err, errno.errorcode.get(err, "?")))
                    return
                info = ws.info(mem_id)
                if info["size"] < length or info["gpuaddr"] == 0:
                    with lock:
                        problems.append("worker %d bad info %s" % (idx, info))
                ids.add(mem_id)
                ferr = ws.free_id(mem_id)
                if ferr:
                    with lock:
                        problems.append("worker %d free id=%d errno=%d" % (idx, mem_id, ferr))
            with lock:
                stats[idx] = (start, time.monotonic(), ids)
        except threading.BrokenBarrierError:
            with lock:
                problems.append("worker %d never released by the start barrier" % idx)
        except CaseResult as res:
            with lock:
                problems.append("worker %d %s" % (idx, res.reason))
            barrier.abort()
        except Exception as exc:  # report any worker failure with its reason
            with lock:
                problems.append("worker %d unexpected %s: %s" % (idx, type(exc).__name__, exc))
            barrier.abort()

    threads = [threading.Thread(target=worker, args=(i,)) for i in range(workers)]
    for t in threads:
        t.start()
    for t in threads:
        t.join(60)
    alive = [t for t in threads if t.is_alive()]
    for idx in sorted(stats):
        st, en, ids = stats[idx]
        detail("worker %d window=%.4f..%.4f s ids=%d" % (idx, st, en, len(ids)))
    if alive:
        fail("%d worker threads did not finish in 60 s" % len(alive))
    if problems:
        fail("; ".join(problems[:5]))
    if len(stats) != workers:
        fail("only %d of %d workers completed" % (len(stats), workers))
    starts = [v[0] for v in stats.values()]
    ends = [v[1] for v in stats.values()]
    if max(starts) >= min(ends):
        fail("worker intervals did not overlap (latest start %.4f >= earliest end %.4f)" % (max(starts), min(ends)))
    if read_mem(addr, length) != data:
        fail("host data changed under concurrent import/free")
    return "%d threads x %d import/info/free rounds on the same range overlapped, no errors" % (workers, rounds)


CASES = {
    "version": case_version,
    "map_user_mem": case_map_user_mem,
    "map_user_mem_invalid": case_map_user_mem_invalid,
    "import_rw": case_import_rw,
    "import_prot": case_import_prot,
    "import_invalid": case_import_invalid,
    "import_split": case_import_split,
    "dmabuf": case_dmabuf,
    "dmabuf_invalid": case_dmabuf_invalid,
}


PARAM_CASES = {"stability": (case_stability, 200), "concurrent": (case_concurrent, 4)}


# run_case(name, param) -> (status, reason)
# Runs one case with the per-process leak guard around it.
def run_case(name, param=None):
    try:
        sess = Session()
    except OSError as exc:
        return "SKIP", "cannot open %s errno=%s" % (DEVICE, exc.errno)
    status, reason = "PASS", ""
    try:
        before = sess.counters()
        try:
            if name in PARAM_CASES:
                reason = PARAM_CASES[name][0](sess, PARAM_CASES[name][1] if param is None else param)
            else:
                reason = CASES[name](sess)
        except CaseResult as res:
            status, reason = res.status, res.reason
        after = sess.counters()
        detail("per-process counters before=%s after=%s" % (before, after))
        if status == "PASS" and after != before:
            status, reason = "FAIL", "per-process KGSL counters did not return to baseline before=%s after=%s" % (before, after)
    finally:
        leaked = sess.close()
    if status == "PASS" and leaked != 0:
        status, reason = "FAIL", "fd count changed by %d after close" % leaked
    return status, reason


# main(argv) -> exit status 0 once a CASE line is printed, 2 on usage error.
def main(argv):
    if len(argv) == 2 and argv[1] == "list":
        print(" ".join(CASES))
        return 0
    names = list(CASES) + list(PARAM_CASES)
    if len(argv) not in (3, 4) or argv[1] != "case" or argv[2] not in names:
        sys.stderr.write("usage: kgsl_uapi_client.py list | case <%s> [count]\n" % "|".join(names))
        return 2
    param = None
    if len(argv) == 4:
        if not argv[3].isdigit() or int(argv[3]) < 1:
            sys.stderr.write("count must be a positive integer\n")
            return 2
        param = int(argv[3])
    try:
        status, reason = run_case(argv[2], param)
    except CaseResult as res:
        status, reason = res.status, res.reason
    except Exception as exc:  # report unexpected client faults as FAIL with text
        status, reason = "FAIL", "client exception %s: %s" % (type(exc).__name__, exc)
    print("CASE\t%s\t%s\t%s" % (argv[2], status, reason.replace("\n", " ")))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
