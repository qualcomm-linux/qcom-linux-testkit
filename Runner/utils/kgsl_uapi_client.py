#!/usr/bin/env python3
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

"""Exercise the KGSL device UAPI (/dev/kgsl-3d0) through ctypes.

The ioctl numbers and structure layouts are written from the public
include/uapi/linux/msm_kgsl.h of qualcomm-linux/kgsl (UAPI client version
below, LP64 layouts). One invocation runs one case, prints a step per line and
ends with "kgsl-uapi: RESULT <PASS|FAIL|SKIP> <reason>". Exit status: 0 PASS,
1 FAIL, 2 SKIP.
"""

import argparse
import ctypes
import errno
import os
import signal
import struct
import sys
import threading
import time

CLIENT_UAPI_MAJOR = 3
KGSL_IOC_TYPE = 0x09
IOC_WRITE = 1
IOC_READ = 2

PROP_DEVICE_INFO = 0x1
PROP_DEVICE_SHADOW = 0x2
PROP_MMU_ENABLE = 0x6
PROP_INTERRUPT_WAITS = 0x7
PROP_VERSION = 0x8
PROP_SPEED_BIN = 0x25
PROP_GPU_MODEL = 0x29
FLAGS_INITIALIZED = 0x4
FLAGS_PER_CONTEXT_TIMESTAMPS = 0x200

SYSFS = "/sys/class/kgsl"
LIBC = ctypes.CDLL(None, use_errno=True)
KPI_GENERIC_P99_CEILING_US = 10000.0
LIBC.mmap.restype = ctypes.c_void_p
LIBC.mmap.argtypes = [ctypes.c_void_p, ctypes.c_size_t, ctypes.c_int,
                      ctypes.c_int, ctypes.c_int, ctypes.c_long]
LIBC.munmap.argtypes = [ctypes.c_void_p, ctypes.c_size_t]
LIBC.mprotect.argtypes = [ctypes.c_void_p, ctypes.c_size_t, ctypes.c_int]
LIBC.ioctl.argtypes = [ctypes.c_int, ctypes.c_ulong, ctypes.c_void_p]
LIBC.ptrace.restype = ctypes.c_long
LIBC.ptrace.argtypes = [ctypes.c_long, ctypes.c_long, ctypes.c_void_p,
                        ctypes.c_void_p]
MAP_FAILED = ctypes.c_void_p(-1).value
PROT_READ, PROT_WRITE = 1, 2
MAP_SHARED = 1
PAGE = os.sysconf("SC_PAGE_SIZE")
QUIET = False
OPTS = None


class GetProperty(ctypes.Structure):
    _fields_ = [("type", ctypes.c_uint), ("value", ctypes.c_void_p),
                ("sizebytes", ctypes.c_size_t)]


class DevInfo(ctypes.Structure):
    _fields_ = [("device_id", ctypes.c_uint), ("chip_id", ctypes.c_uint),
                ("mmu_enabled", ctypes.c_uint),
                ("gmem_gpubaseaddr", ctypes.c_ulong),
                ("gpu_id", ctypes.c_uint), ("gmem_sizebytes", ctypes.c_size_t)]


class ShadowProp(ctypes.Structure):
    _fields_ = [("gpuaddr", ctypes.c_ulong), ("size", ctypes.c_size_t),
                ("flags", ctypes.c_uint)]


class Version(ctypes.Structure):
    _fields_ = [("drv_major", ctypes.c_uint), ("drv_minor", ctypes.c_uint),
                ("dev_major", ctypes.c_uint), ("dev_minor", ctypes.c_uint)]


def ioc(direction, nr, size):
    return (direction << 30) | (size << 16) | (KGSL_IOC_TYPE << 8) | nr


IOCTL_GETPROPERTY = ioc(IOC_READ | IOC_WRITE, 0x2, ctypes.sizeof(GetProperty))


class Verdict(Exception):
    def __init__(self, status, reason):
        Exception.__init__(self, reason)
        self.status = status
        self.reason = reason


def step(text):
    print("kgsl-uapi: " + text, flush=True)


def fail(reason):
    raise Verdict("FAIL", reason)


def skip(reason):
    raise Verdict("SKIP", reason)


def getprop(fd, ptype, buf, size, ptr=None):
    """Return (ret, errno) of one GETPROPERTY call into ctypes buffer buf."""
    req = GetProperty(ptype, ctypes.addressof(buf) if ptr is None else ptr,
                      size)
    ctypes.set_errno(0)
    ret = LIBC.ioctl(fd, IOCTL_GETPROPERTY, ctypes.addressof(req))
    err = ctypes.get_errno() if ret < 0 else 0
    if not QUIET:
        step("getproperty type=0x%x size=%d -> ret=%d errno=%d(%s)" % (
            ptype, size, ret, err, errno.errorcode.get(err, "-")))
    return ret, err


def getstruct(fd, ptype, cls):
    obj = cls()
    ret, err = getprop(fd, ptype, obj, ctypes.sizeof(obj))
    if ret != 0:
        fail("GETPROPERTY type=0x%x failed errno=%d(%s)" % (
            ptype, err, errno.errorcode.get(err, "-")))
    return obj


def expect_err(fd, ptype, buf, size, want, ptr=None, what=""):
    ret, err = getprop(fd, ptype, buf, size, ptr)
    if ret != -1 or err != want:
        fail("%s: type=0x%x size=%d expected errno %s, got ret=%d errno=%d(%s)"
             % (what, ptype, size, errno.errorcode[want], ret, err,
                errno.errorcode.get(err, "-")))


def fd_count():
    return len(os.listdir("/proc/self/fd"))


def proc_state(pid):
    """Per-process KGSL sysfs counters, or None when the node is absent."""
    base = "%s/kgsl/proc/%d" % (SYSFS, pid)
    if not os.path.isdir(base):
        return None
    state = {}
    for root, _dirs, files in os.walk(base):
        for name in files:
            path = os.path.join(root, name)
            try:
                with open(path) as handle:
                    state[path[len(base):]] = handle.read(256).strip()
            except OSError:
                state[path[len(base):]] = "<unreadable>"
    return state


def wait_proc_gone(pid, seconds=5.0):
    end = time.monotonic() + seconds
    while os.path.isdir("%s/kgsl/proc/%d" % (SYSFS, pid)):
        if time.monotonic() > end:
            return False
        time.sleep(0.1)
    return True


def sysfs_text(name):
    try:
        with open("%s/kgsl-3d0/%s" % (SYSFS, name)) as handle:
            return handle.read().strip()
    except OSError:
        return None


def mmap_shadow(fd, shadow, length, prot=PROT_READ):
    ctypes.set_errno(0)
    addr = LIBC.mmap(None, length, prot, MAP_SHARED, fd, shadow.gpuaddr)
    err = ctypes.get_errno()
    if addr == MAP_FAILED or addr is None:
        return None, err
    return addr, 0


def shadow_prop(fd):
    shadow = getstruct(fd, PROP_DEVICE_SHADOW, ShadowProp)
    step("shadow gpuaddr=0x%x size=%d flags=0x%x" % (
        shadow.gpuaddr, shadow.size, shadow.flags))
    if shadow.size == 0 or shadow.size % PAGE:
        fail("DEVICE_SHADOW size=%d is not a non-zero page multiple" %
             shadow.size)
    return shadow


# ---------------------------------------------------------------- cases
def case_version(fd):
    ver = getstruct(fd, PROP_VERSION, Version)
    step("version drv=%d.%d dev=%d.%d" % (ver.drv_major, ver.drv_minor,
                                          ver.dev_major, ver.dev_minor))
    if ver.drv_major < CLIENT_UAPI_MAJOR or ver.dev_major < 3:
        fail("implausible KGSL version drv=%d.%d dev=%d.%d" % (
            ver.drv_major, ver.drv_minor, ver.dev_major, ver.dev_minor))
    again = getstruct(fd, PROP_VERSION, Version)
    if bytes(again) != bytes(ver):
        fail("KGSL_PROP_VERSION changed between two calls")
    return "VERSION drv=%d.%d dev=%d.%d" % (
        ver.drv_major, ver.drv_minor, ver.dev_major, ver.dev_minor)


def case_version_size(fd):
    # kgsl_prop_version() accepts exactly sizeof(struct kgsl_version).
    buf = ctypes.create_string_buffer(256)
    for size in (0, 1, 8, 15, 17, 32, 256):
        expect_err(fd, PROP_VERSION, buf, size, errno.EINVAL,
                   what="VERSION wrong size")
    return "VERSION rejects 7 wrong sizes with EINVAL"


def case_device_info(fd):
    info = getstruct(fd, PROP_DEVICE_INFO, DevInfo)
    step("devinfo device_id=%d chip_id=0x%08x mmu_enabled=%d gpu_id=%d "
         "gmem_size=%d" % (info.device_id, info.chip_id, info.mmu_enabled,
                           info.gpu_id, info.gmem_sizebytes))
    if info.device_id < 1:
        fail("device_id=%d, adreno_prop_device_info reports id+1 >= 1" %
             info.device_id)
    if info.chip_id == 0:
        fail("chip_id is 0, the Adreno core revision is not reported")
    if info.mmu_enabled not in (0, 1):
        fail("mmu_enabled=%d is not a boolean" % info.mmu_enabled)
    sysdev = os.path.exists(SYSFS + "/kgsl-3d0/device")
    step("sysfs %s/kgsl-3d0/device present=%s" % (SYSFS, sysdev))
    if not sysdev:
        fail("DEVICE_INFO answered but %s/kgsl-3d0/device is missing" % SYSFS)
    return "DEVICE_INFO chip_id=0x%08x mmu_enabled=%d" % (
        info.chip_id, info.mmu_enabled)


def case_mmu_interrupt(fd):
    mmu = ctypes.c_int(-1)
    ret, err = getprop(fd, PROP_MMU_ENABLE, mmu, 4)
    if ret != 0:
        fail("MMU_ENABLE failed errno=%d" % err)
    wait = ctypes.c_int(-1)
    ret, err = getprop(fd, PROP_INTERRUPT_WAITS, wait, 4)
    if ret != 0:
        fail("INTERRUPT_WAITS failed errno=%d" % err)
    info = getstruct(fd, PROP_DEVICE_INFO, DevInfo)
    step("mmu_enable=%d devinfo.mmu_enabled=%d interrupt_waits=%d" % (
        mmu.value, info.mmu_enabled, wait.value))
    if mmu.value not in (0, 1) or mmu.value != info.mmu_enabled:
        fail("MMU_ENABLE=%d disagrees with DEVICE_INFO mmu_enabled=%d" % (
            mmu.value, info.mmu_enabled))
    # adreno_prop_s32() returns the constant 1 for INTERRUPT_WAITS.
    if wait.value != 1:
        fail("INTERRUPT_WAITS=%d, adreno_prop_s32 reports 1" % wait.value)
    return "MMU_ENABLE=%d agrees with DEVICE_INFO, INTERRUPT_WAITS=1" % (
        mmu.value)


def case_gpu_model(fd):
    model = ctypes.create_string_buffer(32)
    ret, err = getprop(fd, PROP_GPU_MODEL, model, 32)
    if ret != 0:
        fail("GPU_MODEL failed errno=%d" % err)
    text = model.value.decode("ascii", "replace")
    step("gpu_model property=%r" % text)
    if not text:
        fail("GPU_MODEL property is empty")
    sysfs = sysfs_text("gpu_model")
    step("gpu_model sysfs=%r" % sysfs)
    if sysfs is None:
        # adreno_sysfs_init() creates gpu_model for every KGSL device, so a
        # missing node is a sysfs registration failure, not an absent feature.
        fail("GPU_MODEL=%r answered but %s/kgsl-3d0/gpu_model is missing "
             "(created for every device by adreno_sysfs_init)" % (text, SYSFS))
    if sysfs != text:
        fail("GPU_MODEL property %r differs from sysfs gpu_model %r" % (
            text, sysfs))
    return "GPU_MODEL %r equals sysfs gpu_model" % text


def case_speed_bin(fd):
    vals = []
    for _ in range(3):
        val = ctypes.c_uint(0xFFFFFFFF)
        ret, err = getprop(fd, PROP_SPEED_BIN, val, 4)
        if ret != 0:
            fail("SPEED_BIN failed errno=%d" % err)
        vals.append(val.value)
    step("speed_bin samples=%s" % vals)
    if len(set(vals)) != 1 or vals[0] == 0xFFFFFFFF:
        fail("SPEED_BIN unstable or not written: %s" % vals)
    cell = False
    for root, dirs, files in os.walk("/sys/firmware/devicetree/base"):
        if "nvmem-cell-names" in files and os.path.basename(root).startswith(
                "gpu@"):
            with open(os.path.join(root, "nvmem-cell-names"), "rb") as handle:
                cell = b"speed_bin" in handle.read()
        dirs[:] = [d for d in dirs if root.count("/") < 7]
    step("DT gpu node declares speed_bin nvmem cell=%s" % cell)
    if not cell and vals[0] != 0:
        step("note: no speed_bin cell, non-zero value %d may come from the "
             "soft fuse" % vals[0])
    # The driver reports the raw speed_bin nvmem cell value (or the soft
    # fuse when there is no cell); this case does not read the cell back
    # from userspace to compare it, which stays an open gap.
    return ("SPEED_BIN=%d stable over 3 calls, dt_cell=%s (the value is "
            "not compared with the nvmem cell from userspace)"
            % (vals[0], cell))


def case_truncated(fd):
    full = DevInfo()
    ret, err = getprop(fd, PROP_DEVICE_INFO, full, ctypes.sizeof(full))
    if ret != 0:
        fail("DEVICE_INFO failed errno=%d" % err)
    canary = b"\xa5"
    # copy_prop() copies min(sizeof(prop), sizebytes) and returns 0.
    for size in (0, 4, 16, ctypes.sizeof(full) - 1, ctypes.sizeof(full),
                 64):
        buf = ctypes.create_string_buffer(canary * 64, 64)
        ret, err = getprop(fd, PROP_DEVICE_INFO, buf, size)
        want = min(size, ctypes.sizeof(full))
        raw = buf.raw
        if ret != 0:
            fail("DEVICE_INFO sizebytes=%d returned ret=%d errno=%d, "
                 "copy_prop truncates and returns 0" % (size, ret, err))
        # The first 12 bytes are device_id, chip_id and mmu_enabled; the
        # padding after them is not initialised by the kernel.
        head = min(want, 12)
        if raw[:head] != bytes(full)[:head]:
            fail("DEVICE_INFO sizebytes=%d wrote %s, expected prefix %s" % (
                size, raw[:head].hex(), bytes(full)[:head].hex()))
        if raw[want:] != canary * (64 - want):
            fail("DEVICE_INFO sizebytes=%d wrote beyond %d bytes: %s" % (
                size, want, raw.hex()))
    return "DEVICE_INFO truncated/oversized sizebytes never write past the " \
           "requested or structure size"


def case_null_buffer(fd):
    buf = ctypes.create_string_buffer(64)
    for ptype, size in ((PROP_DEVICE_INFO, 40), (PROP_VERSION, 16),
                        (PROP_MMU_ENABLE, 4), (PROP_DEVICE_SHADOW, 24)):
        expect_err(fd, ptype, buf, size, errno.EFAULT, ptr=0,
                   what="NULL value")
        expect_err(fd, ptype, buf, size, errno.EFAULT, ptr=1,
                   what="bad value pointer")
    return "NULL and bad value pointers fail with EFAULT for 4 properties"


def case_invalid_type(fd):
    buf = ctypes.create_string_buffer(64)
    # No handler in kgsl_property_funcs or adreno_property_funcs -> ENODEV.
    for ptype in (0x0, 0xA, 0x7FFF, 0xDEADBEEF, 0xFFFFFFFF):
        expect_err(fd, ptype, buf, 64, errno.ENODEV, what="undefined type")
    return "5 undefined property types fail with ENODEV"


def case_shadow_map(fd):
    shadow = shadow_prop(fd)
    want = FLAGS_INITIALIZED | FLAGS_PER_CONTEXT_TIMESTAMPS
    if shadow.flags & want != want:
        fail("DEVICE_SHADOW flags=0x%x lack INITIALIZED|PER_CONTEXT_"
             "TIMESTAMPS (0x%x)" % (shadow.flags, want))
    first, err1 = mmap_shadow(fd, shadow, shadow.size)
    second, err2 = mmap_shadow(fd, shadow, shadow.size)
    step("mmap A=%s errno=%d B=%s errno=%d" % (first, err1, second, err2))
    if first is None or second is None:
        fail("read-only mmap of the memstore failed errno=%d/%d" % (
            err1, err2))
    same = False
    try:
        for _ in range(50):
            data_a = ctypes.string_at(first, shadow.size)
            data_b = ctypes.string_at(second, shadow.size)
            if data_a == data_b:
                same = True
                break
        step("first words=%s identical_views=%s" % (
            struct.unpack("<4I", data_a[:16]), same))
    finally:
        LIBC.munmap(first, shadow.size)
        LIBC.munmap(second, shadow.size)
    if not same:
        fail("two mappings of the memstore never showed identical content "
             "in 50 back-to-back reads")
    return "memstore size=%d mapped twice read-only with coherent content" % (
        shadow.size)


def case_shadow_refused(fd):
    shadow = shadow_prop(fd)
    # kgsl_mmap_memstore(): VM_WRITE -> EPERM; vma size != memstore -> EINVAL.
    for prot, label in ((PROT_WRITE, "PROT_WRITE"),
                        (PROT_READ | PROT_WRITE, "PROT_READ|PROT_WRITE")):
        addr, err = mmap_shadow(fd, shadow, shadow.size, prot)
        step("mmap %s -> addr=%s errno=%d" % (label, addr, err))
        if addr is not None:
            LIBC.munmap(addr, shadow.size)
            fail("writable mmap (%s) of the memstore succeeded" % label)
        if err != errno.EPERM:
            fail("writable mmap (%s) failed with errno=%d, expected EPERM" %
                 (label, err))
    sizes = [shadow.size + PAGE, shadow.size * 2]
    if shadow.size > PAGE:
        sizes.append(shadow.size - PAGE)
    for size in sizes:
        addr, err = mmap_shadow(fd, shadow, size)
        step("mmap size=%d (memstore %d) -> addr=%s errno=%d" % (
            size, shadow.size, addr, err))
        if addr is not None:
            LIBC.munmap(addr, size)
            fail("partial or oversized memstore mmap size=%d succeeded" % size)
        if err != errno.EINVAL:
            fail("memstore mmap size=%d failed with errno=%d, expected "
                 "EINVAL" % (size, err))
    addr, err = mmap_shadow(fd, shadow, shadow.size)
    if addr is None:
        fail("read-only memstore mmap failed errno=%d" % err)
    try:
        ctypes.set_errno(0)
        ret = LIBC.mprotect(addr, shadow.size, PROT_READ | PROT_WRITE)
        err = ctypes.get_errno()
        step("mprotect(PROT_WRITE) -> ret=%d errno=%d" % (ret, err))
        if ret == 0:
            fail("mprotect made the read-only memstore mapping writable")
        if err != errno.EACCES:
            fail("mprotect(PROT_WRITE) errno=%d, expected EACCES "
                 "(VM_MAYWRITE cleared)" % err)
    finally:
        LIBC.munmap(addr, shadow.size)
    return "writable, partial and oversized memstore mappings refused"


def case_read_write(fd, device):
    # kgsl_read() serves the fixed legacy message through
    # simple_read_from_buffer(); kgsl_fops has no write method.
    msg = b"OH HAI GPU\n\x00"
    got = os.read(fd, 64)
    step("read(64) -> %r" % got)
    if got != msg:
        fail("read() returned %r, expected the driver message %r" % (
            got, msg))
    again = os.read(fd, 64)
    step("second read -> %r" % again)
    if again != b"":
        fail("read() past the message returned %r, expected EOF" % again)
    # kgsl_fops has no llseek: the node is non-seekable (lseek gives ESPIPE
    # on the target), so a fresh open provides the position 0 re-read.
    fd2 = os.open(device, os.O_RDWR)
    try:
        part = os.read(fd2, 4)
    finally:
        os.close(fd2)
    step("fresh open read(4) -> %r" % part)
    if part != msg[:4]:
        fail("read(4) on a fresh open returned %r" % part)
    try:
        os.write(fd, b"x")
    except OSError as exc:
        step("write -> errno=%d" % exc.errno)
        if exc.errno != errno.EINVAL:
            fail("write() errno=%d, expected EINVAL" % exc.errno)
    else:
        fail("write() to the KGSL device succeeded")
    return "read serves the driver message once, write fails with EINVAL"


def sweep_child(device):
    """Run the malformed-ioctl sweep in a child with its own KGSL fd."""
    cfd = os.open(device, os.O_RDWR)
    zero = ctypes.create_string_buffer(4096)
    problems = []
    stats = {}

    def alarm(_sig, _frm):
        raise TimeoutError()

    signal.signal(signal.SIGALRM, alarm)
    for nr in range(0x00, 0x80):
        variants = (("null-ptr", ioc(3, nr, 8), 0, True),
                    ("size0-zero-buf", ioc(3, nr, 0),
                     ctypes.addressof(zero), False),
                    ("size4096-null", ioc(3, nr, 4096), 0, True))
        for label, cmd, arg, must_fail in variants:
            ctypes.set_errno(0)
            signal.alarm(8)
            try:
                ret = LIBC.ioctl(cfd, cmd, arg)
            except TimeoutError:
                problems.append("nr=0x%02x %s hung >8 s" % (nr, label))
                print("kgsl-uapi: sweep nr=0x%02x %s HUNG" % (nr, label),
                      flush=True)
                os._exit(3)
            finally:
                signal.alarm(0)
            err = ctypes.get_errno() if ret < 0 else 0
            stats[(label, err)] = stats.get((label, err), 0) + 1
            if must_fail and ret == 0:
                problems.append("nr=0x%02x %s succeeded with a NULL pointer"
                                % (nr, label))
            if nr in (0x2, 0x32, 0x2f, 0x13, 0x3d, 0x4a) or ret == 0:
                print("kgsl-uapi: sweep nr=0x%02x %s ret=%d errno=%d" % (
                    nr, label, ret, err), flush=True)
    for (label, err), cnt in sorted(stats.items()):
        print("kgsl-uapi: sweep summary %s errno=%d(%s) x%d" % (
            label, err, errno.errorcode.get(err, "ok"), cnt), flush=True)
    os.close(cfd)
    for text in problems[:20]:
        print("kgsl-uapi: sweep PROBLEM " + text, flush=True)
    os._exit(1 if problems else 0)


def run_child(func, *args, timeout=35):
    pid = os.fork()
    if pid == 0:
        try:
            func(*args)
        except BaseException as exc:  # pylint: disable=broad-except
            print("kgsl-uapi: child exception %r" % (exc,), flush=True)
        os._exit(4)
    end = time.monotonic() + timeout
    while True:
        done, status = os.waitpid(pid, os.WNOHANG)
        if done:
            return pid, status
        if time.monotonic() > end:
            os.kill(pid, signal.SIGKILL)
            os.waitpid(pid, 0)
            return pid, None
        time.sleep(0.05)


def case_malformed_ioctl(fd, device):
    # Derive the sweep bound from the case timeout, keeping a margin below
    # the shell wrapper's deadline so the client reports the hang itself.
    case_to = getattr(OPTS, "timeout", 0) or 45
    sweep_to = max(10, case_to - 10)
    began = time.monotonic()
    pid, status = run_child(sweep_child, device, timeout=sweep_to)
    step("sweep duration %.2f s (bound %d s, case timeout %d s)" % (
        time.monotonic() - began, sweep_to, case_to))
    if status is None:
        fail("malformed-ioctl sweep did not finish within %d s (child %d "
             "killed)" % (sweep_to, pid))
    if os.WIFSIGNALED(status):
        fail("sweep child died with signal %d" % os.WTERMSIG(status))
    code = os.WEXITSTATUS(status)
    if code != 0:
        fail("malformed-ioctl sweep reported problems, child exit=%d" % code)
    if not wait_proc_gone(pid):
        fail("KGSL per-process node proc/%d still present 5 s after the "
             "sweep child exited" % pid)
    return "128 ioctl numbers x 3 malformed encodings failed cleanly"


def fork_child(fd):
    ver = Version()
    ret, err = getprop(fd, PROP_VERSION, ver, 16)
    if ret != 0:
        print("kgsl-uapi: child VERSION failed errno=%d" % err, flush=True)
        os._exit(1)
    try:
        shadow = getstruct(fd, PROP_DEVICE_SHADOW, ShadowProp)
    except Verdict:
        os._exit(1)
    addr, err = mmap_shadow(fd, shadow, shadow.size)
    print("kgsl-uapi: child mmap on inherited fd -> addr=%s errno=%d" % (
        addr, err), flush=True)
    if addr is not None:
        os._exit(2)
    # kgsl_mmap(): vma->vm_mm != private->mm -> EACCES.
    os._exit(0 if err == errno.EACCES else 3)


def case_fork_fd(fd):
    before = getstruct(fd, PROP_VERSION, Version)
    pid, status = run_child(fork_child, fd)
    if status is None or not os.WIFEXITED(status):
        fail("forked child hung or crashed (status=%s)" % status)
    code = os.WEXITSTATUS(status)
    step("child exit=%d" % code)
    msgs = {1: "child could not use GETPROPERTY on the inherited fd",
            2: "child mapped the parent's memstore through the inherited fd",
            3: "child mmap failed with an errno other than EACCES",
            4: "child raised an exception"}
    if code:
        fail(msgs.get(code, "child exit=%d" % code))
    after = getstruct(fd, PROP_VERSION, Version)
    if bytes(after) != bytes(before):
        fail("parent VERSION changed after the child exited")
    return "child GETPROPERTY works, child mmap refused with EACCES"


def case_multi_open(fd, device):
    count = 64
    limit = os.sysconf("SC_OPEN_MAX") if hasattr(os, "sysconf") else 1024
    base = fd_count()
    if base + count + 8 > limit:
        skip("RLIMIT_NOFILE=%d too small for %d opens" % (limit, count))
    fds = []
    ref = bytes(getstruct(fd, PROP_VERSION, Version))
    try:
        for idx in range(count):
            new = os.open(device, os.O_RDWR)
            fds.append(new)
            ver = Version()
            ret, err = getprop(new, PROP_VERSION, ver, 16)
            if ret != 0 or bytes(ver) != ref:
                fail("open #%d: VERSION ret=%d errno=%d or differs" % (
                    idx, ret, err))
        step("%d concurrent opens answered (fd count %d)" % (
            count, fd_count()))
    finally:
        for new in fds:
            os.close(new)
    return "%d simultaneous opens each answered GETPROPERTY" % count


def ptrace_child(device, wfd):
    ctypes.set_errno(0)
    if LIBC.ptrace(0, 0, None, None) != 0:  # PTRACE_TRACEME
        os.write(wfd, b"TRACEME %d\n" % ctypes.get_errno())
        os._exit(3)
    cfd = os.open(device, os.O_RDWR)
    shadow = getstruct(cfd, PROP_DEVICE_SHADOW, ShadowProp)
    addr, err = mmap_shadow(cfd, shadow, shadow.size)
    if addr is None:
        os.write(wfd, b"ERR %d\n" % err)
        os._exit(1)
    word = struct.unpack("<Q", ctypes.string_at(addr, 8))[0]
    os.write(wfd, b"OK %d %d\n" % (addr, word))
    os.kill(os.getpid(), signal.SIGSTOP)
    os._exit(0)


def case_ptrace_peek(fd, device):
    rfd, wfd = os.pipe()
    pid = os.fork()
    if pid == 0:
        os.close(rfd)
        try:
            ptrace_child(device, wfd)
        except BaseException:  # pylint: disable=broad-except
            os._exit(5)
    os.close(wfd)
    reaped = False
    try:
        done, status = os.waitpid(pid, os.WUNTRACED)
        # An exited child (TRACEME refused, mmap error, exception) is
        # already reaped: it must not be killed or waited for again.
        reaped = os.WIFEXITED(status) or os.WIFSIGNALED(status)
        line = os.read(rfd, 128).decode().split()
        step("tracee stop status=0x%x report=%s" % (status, line))
        if line[:1] == ["TRACEME"]:
            scope = "unknown"
            try:
                with open("/proc/sys/kernel/yama/ptrace_scope") as fh:
                    scope = fh.read().strip()
            except OSError:
                pass
            skip("tracing refused by policy: PTRACE_TRACEME errno=%s "
                 "(yama ptrace_scope=%s), the GPU mapping cannot be peeked" % (
                     line[1] if len(line) > 1 else "?", scope))
        if not os.WIFSTOPPED(status) or line[:1] != ["OK"]:
            fail("tracee did not map the memstore and stop: %s" % line)
        addr = int(line[1])
        ctypes.set_errno(0)
        val = LIBC.ptrace(2, pid, ctypes.c_void_p(addr), None)  # PEEKDATA
        err = ctypes.get_errno()
        step("PTRACE_PEEKDATA(0x%x) -> value=0x%x errno=%d(%s)" % (
            addr, val & (2 ** 64 - 1), err, errno.errorcode.get(err, "ok")))
        # A VM_IO/PFNMAP GPU mapping may refuse access_process_vm() with EIO;
        # a successful peek is also fine. Anything else is unexpected.
        if err not in (0, errno.EIO, errno.EFAULT):
            fail("PEEKDATA of a GPU mapping failed with errno=%d" % err)
        outcome = "read word" if err == 0 else "refused errno=%d" % err
    finally:
        if not reaped:
            try:
                os.kill(pid, signal.SIGKILL)
                os.waitpid(pid, 0)
            except (ProcessLookupError, ChildProcessError):
                pass
        os.close(rfd)
    if not wait_proc_gone(pid):
        fail("KGSL per-process node proc/%d still present 5 s after the "
             "tracee was killed" % pid)
    return "ptrace PEEKDATA of a GPU mapping %s, tracer and kernel alive" % (
        outcome)


def reference_props(fd):
    """Reference answers for the properties the load cases compare."""
    ver = getstruct(fd, PROP_VERSION, Version)
    info = getstruct(fd, PROP_DEVICE_INFO, DevInfo)
    mmu = ctypes.c_int(-1)
    ret, err = getprop(fd, PROP_MMU_ENABLE, mmu, 4)
    if ret != 0:
        fail("MMU_ENABLE failed errno=%d" % err)
    return bytes(ver), bytes(info)[:12], mmu.value


def check_props(fd, ref):
    """One round of three getproperty calls, True when all match ref."""
    ver = Version()
    info = DevInfo()
    mmu = ctypes.c_int(-1)
    if getprop(fd, PROP_VERSION, ver, 16)[0] != 0 or bytes(ver) != ref[0]:
        return "VERSION"
    if (getprop(fd, PROP_DEVICE_INFO, info, ctypes.sizeof(info))[0] != 0 or
            bytes(info)[:12] != ref[1]):
        return "DEVICE_INFO"
    if getprop(fd, PROP_MMU_ENABLE, mmu, 4)[0] != 0 or mmu.value != ref[2]:
        return "MMU_ENABLE"
    return None


def _conc_round(fd, device, ref, nthreads, iters):
    global QUIET
    barrier = threading.Barrier(nthreads)
    results = [None] * nthreads
    finished = threading.Semaphore(0)
    all_done = threading.Event()

    def worker(idx):
        mine = fd
        bad = None
        done = 0
        try:
            if idx % 2 == 0:
                try:
                    mine = os.open(device, os.O_RDWR)
                except OSError as exc:
                    mine = fd
                    barrier.abort()
                    raise RuntimeError("open of %s failed errno=%d (%s)" % (
                        device, exc.errno, errno.errorcode.get(exc.errno, "?")))
            barrier.wait(30)
            start = time.monotonic()
            for done in range(1, iters + 1):
                bad = check_props(mine, ref)
                if bad:
                    break
            finished.release()
            # keep issuing checked calls until every worker has done its
            # own rounds, so a late-starting thread still overlaps the rest
            extra = 0
            while not bad and not all_done.is_set() and extra < 10 * iters:
                bad = check_props(mine, ref)
                extra += 1
            end = time.monotonic()
        except Exception as exc:  # pylint: disable=broad-except
            bad = "exception %r" % (exc,)
            start = end = time.monotonic()
            finished.release()
        finally:
            if mine != fd:
                os.close(mine)
        results[idx] = (start, end, done, bad)

    QUIET = True
    threads = [threading.Thread(target=worker, args=(i,))
               for i in range(nthreads)]
    for thr in threads:
        thr.start()
    for _ in threads:
        if not finished.acquire(timeout=120):
            break
    all_done.set()
    for thr in threads:
        thr.join(120)
    QUIET = False
    if any(r is None for r in results):
        fail("a worker did not finish within 120 s")
    for idx, (start, end, done, bad) in enumerate(results):
        step("worker %d iterations=%d span=%.3f s result=%s" % (
            idx, done, end - start, bad or "ok"))
    badw = [i for i, r in enumerate(results) if r[3]]
    # A worker whose open failed aborts the barrier, so the others end with
    # BrokenBarrierError; name the worker with the primary error.
    badw.sort(key=lambda i: "BrokenBarrierError" in results[i][3])
    if badw:
        fail("worker %d returned wrong data or errno in %s after %d "
             "iterations" % (badw[0], results[badw[0]][3], results[badw[0]][2]))
    overlap = min(r[1] for r in results) - max(r[0] for r in results)
    shortest = min(r[1] - r[0] for r in results)
    step("start-gated overlap=%.3f s shortest worker=%.3f s" % (
        overlap, shortest))
    return overlap, shortest


def case_concurrency(fd, device):
    cpus = os.cpu_count() or 2
    nthreads = OPTS.threads if OPTS.threads > 0 else max(2, min(cpus, 8))
    iters = OPTS.iterations if OPTS.iterations > 0 else 3000
    ref = reference_props(fd)
    step("threads=%d iterations=%d cpus=%d (even threads own an fd, odd "
         "threads share the main fd)" % (nthreads, iters, cpus))
    overlap = shortest = 0.0
    for attempt in range(4):
        overlap, shortest = _conc_round(fd, device, ref, nthreads, iters)
        if overlap > 0 and overlap >= 0.5 * shortest:
            break
        if attempt == 3:
            fail("workers did not overlap after %d rounds: common window "
                 "%.3f s of %.3f s at %d iterations" % (
                     attempt + 1, overlap, shortest, iters))
        iters *= 2
        step("overlap %.3f s of %.3f s too short, doubling iterations to "
             "%d and retrying" % (overlap, shortest, iters))
    return "%d workers x %d rounds correct, common window %.3f s" % (
        nthreads, iters, overlap)


def vm_rss_kb():
    with open("/proc/self/status") as handle:
        for line in handle:
            if line.startswith("VmRSS:"):
                return int(line.split()[1])
    return 0


def meminfo_kb(key):
    try:
        with open("/proc/meminfo") as handle:
            for line in handle:
                if line.startswith(key + ":"):
                    return int(line.split()[1])
    except OSError:
        pass
    return -1


def case_stability(fd, device):
    global QUIET
    iters = OPTS.iterations if OPTS.iterations > 0 else 1000
    opens = OPTS.open_iterations if OPTS.open_iterations > 0 else 50
    ref = reference_props(fd)
    shadow = shadow_prop(fd)
    base_fd, base_thr, base_rss = fd_count(), len(os.listdir("/proc/self/task")), vm_rss_kb()
    mem0, slab0 = meminfo_kb("MemAvailable"), meminfo_kb("SUnreclaim")
    step("baseline fds=%d threads=%d rss=%d kB iterations=%d open_iterations=%d "
         "duration=%d s" % (base_fd, base_thr, base_rss, iters, opens,
                            OPTS.duration))
    QUIET = True
    start = time.monotonic()
    rounds = 0
    try:
        while True:
            for idx in range(1, iters + 1):
                bad = check_props(fd, ref)
                if bad:
                    fail("getproperty %s wrong at round %d iteration %d" % (
                        bad, rounds, idx))
                if idx % max(1, iters // 5) == 0:
                    step("round %d iter %d fds=%d threads=%d rss=%d kB "
                         "elapsed=%.1f s" % (
                             rounds, idx, fd_count(),
                             len(os.listdir("/proc/self/task")), vm_rss_kb(),
                             time.monotonic() - start))
            for idx in range(1, opens + 1):
                new = os.open(device, os.O_RDWR)
                try:
                    ver = Version()
                    if getprop(new, PROP_VERSION, ver, 16)[0] != 0 or \
                            bytes(ver) != ref[0]:
                        fail("open/close %d: VERSION failed or differs" % idx)
                    addr, err = mmap_shadow(new, shadow, shadow.size)
                    if addr is None:
                        fail("open/close %d: memstore mmap errno=%d" % (
                            idx, err))
                    ctypes.string_at(addr, 8)
                    LIBC.munmap(addr, shadow.size)
                finally:
                    os.close(new)
                if fd_count() != base_fd:
                    fail("open/close %d: fd count %d != baseline %d" % (
                        idx, fd_count(), base_fd))
            rounds += 1
            if OPTS.duration <= 0 or time.monotonic() - start >= OPTS.duration:
                break
    finally:
        QUIET = False
    thr, rss = len(os.listdir("/proc/self/task")), vm_rss_kb()
    step("end fds=%d threads=%d rss=%d kB (baseline rss %d kB, reported only)"
         % (fd_count(), thr, rss, base_rss))
    mem1, slab1 = meminfo_kb("MemAvailable"), meminfo_kb("SUnreclaim")
    step("kernel memory MemAvailable %d -> %d kB, SUnreclaim %d -> %d kB "
         "(gated only with --max-slab-growth-kb)" % (
             mem0, mem1, slab0, slab1))
    if thr != base_thr:
        fail("thread count %d != baseline %d" % (thr, base_thr))
    if OPTS.max_slab_growth_kb > 0:
        if slab0 < 0 or slab1 < 0:
            fail("SUnreclaim unreadable, cannot apply --max-slab-growth-kb")
        if slab1 - slab0 > OPTS.max_slab_growth_kb:
            fail("SUnreclaim grew %d kB (%d -> %d) above --max-slab-growth-kb %d"
                 % (slab1 - slab0, slab0, slab1, OPTS.max_slab_growth_kb))
        step("SUnreclaim growth %d kB within limit %d kB" % (
            slab1 - slab0, OPTS.max_slab_growth_kb))
    if not os.path.exists(SYSFS + "/kgsl-3d0/device"):
        fail("KGSL device sysfs node vanished during the run")
    return "%d rounds x (%d getproperty rounds + %d open/close) correct, " \
           "no fd or thread drift" % (rounds, iters, opens)


def percentile(sorted_vals, pct):
    return sorted_vals[min(len(sorted_vals) - 1,
                           int(len(sorted_vals) * pct / 100.0))]


def case_kpi(fd):
    runs = OPTS.runs if OPTS.runs > 0 else 5
    calls = OPTS.iterations if OPTS.iterations > 0 else 2000
    warm = 200
    ref = reference_props(fd)
    if check_props(fd, ref):
        fail("data check before measurement failed")
    buf = Version()
    req = GetProperty(PROP_VERSION, ctypes.addressof(buf), 16)
    addr = ctypes.addressof(req)
    clock = time.perf_counter_ns
    for _ in range(warm):
        if LIBC.ioctl(fd, IOCTL_GETPROPERTY, addr) != 0:
            fail("warm-up ioctl failed errno=%d" % ctypes.get_errno())
    rows = []
    for run in range(runs):
        lat = []
        for _ in range(calls):
            t0 = clock()
            ret = LIBC.ioctl(fd, IOCTL_GETPROPERTY, addr)
            t1 = clock()
            if ret != 0 or buf.drv_major < CLIENT_UAPI_MAJOR:
                fail("measurement invalid: ioctl ret=%d errno=%d" % (
                    ret, ctypes.get_errno()))
            lat.append((t1 - t0) / 1000.0)
        lat.sort()
        rows.append((run + 1, lat[0], percentile(lat, 50),
                     percentile(lat, 99), lat[-1]))
    lines = ["run\tmin_us\tp50_us\tp99_us\tmax_us"]
    for row in rows:
        lines.append("%d\t%.2f\t%.2f\t%.2f\t%.2f" % row)
    p50s = sorted(r[2] for r in rows)
    p99s = sorted(r[3] for r in rows)
    med50, med99 = p50s[len(p50s) // 2], p99s[len(p99s) // 2]
    lines.append("median\t%.2f\t%.2f\t%.2f\t%.2f" % (
        min(r[1] for r in rows), med50, med99, max(r[4] for r in rows)))
    for line in lines:
        step("kpi " + line.replace("\t", " "))
    if OPTS.results_dir:
        with open(os.path.join(OPTS.results_dir, "kgsl_getproperty_latency.tsv"),
                  "w") as handle:
            handle.write("\n".join(lines) + "\n")
    step("workload=KGSL_PROP_VERSION getproperty ioctl, %d warm-up, %d runs x "
         "%d calls" % (warm, runs, calls))
    # Generic sanity bound, not a board value (no goal is documented for
    # this call): GETPROPERTY(VERSION) copies 16 bytes to user space, so a
    # median p99 above one scheduler tick class (10 ms) means the call
    # stalled in the driver. Operator goals below stay optional and tighter.
    step("kpi generic bound: median p99 <= %.0f us (sanity bound, not a "
         "board goal); goals p50<=%s p99<=%s" % (
             KPI_GENERIC_P99_CEILING_US,
             OPTS.max_p50_us or "report-only", OPTS.max_p99_us or "report-only"))
    if med99 > KPI_GENERIC_P99_CEILING_US:
        fail("median p99 %.2f us above the generic %.0f us sanity bound "
             "(GETPROPERTY stalled in the driver)" % (
                 med99, KPI_GENERIC_P99_CEILING_US))
    if OPTS.max_p50_us > 0 and med50 > OPTS.max_p50_us:
        fail("median p50 %.2f us above goal %.2f us" % (med50, OPTS.max_p50_us))
    if OPTS.max_p99_us > 0 and med99 > OPTS.max_p99_us:
        fail("median p99 %.2f us above goal %.2f us" % (med99, OPTS.max_p99_us))
    return "getproperty latency median p50=%.2f us p99=%.2f us over %d runs (within the generic %.0f us p99 bound)" \
           % (med50, med99, runs, KPI_GENERIC_P99_CEILING_US)


CASES = {
    "version": case_version,
    "version_size": case_version_size,
    "device_info": case_device_info,
    "mmu_interrupt": case_mmu_interrupt,
    "gpu_model": case_gpu_model,
    "speed_bin": case_speed_bin,
    "truncated_buffer": case_truncated,
    "null_buffer": case_null_buffer,
    "invalid_type": case_invalid_type,
    "shadow_map": case_shadow_map,
    "shadow_refused": case_shadow_refused,
    "read_write": case_read_write,
    "malformed_ioctl": case_malformed_ioctl,
    "fork_fd": case_fork_fd,
    "multi_open": case_multi_open,
    "ptrace_peek": case_ptrace_peek,
    "concurrency": case_concurrency,
    "stability": case_stability,
    "kpi_getproperty": case_kpi,
}
NEEDS_DEVICE = ("read_write", "malformed_ioctl", "multi_open", "ptrace_peek",
                "concurrency", "stability")
FUNCTIONAL = ["version", "version_size", "device_info", "mmu_interrupt",
              "gpu_model", "speed_bin", "truncated_buffer", "null_buffer",
              "invalid_type", "shadow_map", "shadow_refused", "read_write",
              "malformed_ioctl", "fork_fd", "multi_open", "ptrace_peek"]


def run_case(name, device):
    try:
        fd = os.open(device, os.O_RDWR)
    except FileNotFoundError:
        return "SKIP", "%s is absent" % device
    except OSError as exc:
        return "FAIL", "open(%s) failed errno=%d(%s)" % (
            device, exc.errno, errno.errorcode.get(exc.errno, "-"))
    pid = os.getpid()
    fds_before = fd_count()
    state_before = proc_state(pid)
    step("case=%s device=%s pid=%d fds=%d proc_node=%s" % (
        name, device, pid, fds_before, state_before is not None))
    try:
        ver = Version()
        ret, err = getprop(fd, PROP_VERSION, ver, 16)
        if ret != 0:
            return "FAIL", "prerequisite VERSION failed errno=%d" % err
        if ver.drv_major < CLIENT_UAPI_MAJOR:
            return "SKIP", ("KGSL UAPI drv version %d.%d is older than the "
                            "client layouts (major %d)" % (
                                ver.drv_major, ver.drv_minor,
                                CLIENT_UAPI_MAJOR))
        if name in NEEDS_DEVICE:
            reason = CASES[name](fd, device)
        else:
            reason = CASES[name](fd)
        # Leak guard: this process keeps one fd, so its counters and fd
        # table must be back at the baseline after the case.
        fds_after = fd_count()
        state_after = proc_state(pid)
        if state_before is not None and state_after != state_before:
            # Counters may update lazily after munmap/close: settle, re-read.
            for _ in range(10):
                time.sleep(0.2)
                state_after = proc_state(pid)
                if state_after == state_before:
                    break
        step("guard fds %d -> %d proc_node before=%s after=%s" % (
            fds_before, fds_after, state_before is not None,
            state_after is not None))
        if fds_after != fds_before:
            return "FAIL", "fd leak: %d open fds before, %d after" % (
                fds_before, fds_after)
        if state_before is not None and state_after != state_before:
            diff = sorted(k for k in set(state_before) | set(state_after)
                          if state_before.get(k) != state_after.get(k))
            for key in diff[:10]:
                step("proc counter %s: %s -> %s" % (
                    key, state_before.get(key), state_after.get(key)))
            return "FAIL", "per-process KGSL counters changed: %s" % (
                ",".join(diff[:5]))
        return "PASS", reason
    except Verdict as verdict:
        return verdict.status, verdict.reason
    finally:
        os.close(fd)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--device", default="/dev/kgsl-3d0")
    parser.add_argument("--case")
    parser.add_argument("--list", action="store_true")
    parser.add_argument("--threads", type=int, default=0)
    parser.add_argument("--iterations", type=int, default=0)
    parser.add_argument("--open-iterations", type=int, default=0)
    parser.add_argument("--duration", type=int, default=0)
    parser.add_argument("--max-slab-growth-kb", type=int, default=0)
    parser.add_argument("--runs", type=int, default=0)
    parser.add_argument("--max-p50-us", type=float, default=0)
    parser.add_argument("--max-p99-us", type=float, default=0)
    parser.add_argument("--results-dir", default="")
    parser.add_argument("--timeout", type=int, default=45,
                        help="case timeout in s, bounds inner waits")
    args = parser.parse_args()
    global OPTS
    OPTS = args
    if args.list:
        print(" ".join(FUNCTIONAL))
        return 0
    if args.case not in CASES:
        print("kgsl-uapi: RESULT FAIL unknown case %r" % args.case)
        return 1
    status, reason = run_case(args.case, args.device)
    print("kgsl-uapi: RESULT %s %s" % (status, reason), flush=True)
    return {"PASS": 0, "FAIL": 1, "SKIP": 2}[status]


if __name__ == "__main__":
    sys.exit(main())
