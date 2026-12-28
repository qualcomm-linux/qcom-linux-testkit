#!/usr/bin/env python3
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
"""FastRPC ioctl negative-probe client (ioctl numbers of include/uapi/misc/fastrpc.h).

  probe NODE [--timeout S]   run every invalid request on a fresh fd in a forked
                             child; one "PROBE ..." line each; exit 0 when all
                             were rejected as required, 1 otherwise
  control NODE [--timeout S] valid GET_DSP_INFO (attribute 0) on a fresh fd
  list                       print probe names
"""
import ctypes
import errno
import mmap
import os
import select
import signal
import struct
import sys
import time

IOC_NONE, IOC_WRITE, IOC_READ = 0, 1, 2


def _ioc(d, t, nr, size):
    return (d << 30) | (size << 16) | (ord(t) << 8) | nr


def _iowr(nr, size):
    return _ioc(IOC_READ | IOC_WRITE, "R", nr, size)


def _io(nr):
    return _ioc(IOC_NONE, "R", nr, 0)


FREE_DMA_BUFF = _iowr(2, 4)
INVOKE = _iowr(3, 16)
INIT_ATTACH = _io(4)
INIT_CREATE = _iowr(5, 24)
MMAP = _iowr(6, 32)
MUNMAP = _iowr(7, 16)
INIT_CREATE_STATIC = _iowr(9, 16)
ALLOC_DMA_BUFF = _iowr(1, 16)
MEM_MAP = _iowr(10, 64)
MEM_UNMAP = _iowr(11, 48)
SET_OPTION = _iowr(12, 32)
GET_DSP_INFO = _iowr(13, 28)

ADSP_MMAP_ADD_PAGES = 0x1000
INIT_FILELEN_MAX = 2 * 1024 * 1024
MAX_DSP_ATTRIBUTES = 256

libc = ctypes.CDLL(None, use_errno=True)
libc.ioctl.argtypes = [ctypes.c_int, ctypes.c_ulong, ctypes.c_void_p]
libc.ioctl.restype = ctypes.c_int


def unmapped_address():
    m = mmap.mmap(-1, 4096)
    addr = ctypes.addressof(ctypes.c_char.from_buffer(m))
    # Dropping the exported buffer pointer lets close() unmap the page.
    return m, addr


# Each probe: name, builder(returns (cmd, struct-bytes or None, raw-arg or None, fd-extra)),
# allowed errno names, strict (a different errno is a FAIL, decided by the driver code).
def probes():
    return [
        ("unknown_cmd_R99", lambda: (_io(99), None, 0), ["ENOTTY"], True),
        ("unknown_cmd_foreign_type", lambda: (_ioc(IOC_NONE, "X", 1, 0), None, 0), ["ENOTTY"], True),
        ("free_dma_buff_unknown_fd", lambda: (FREE_DMA_BUFF, struct.pack("<I", 9999), None),
         ["ENOTTY", "EBADF", "EINVAL"], False),
        ("invoke_init_handle_from_user_before_attach",
         lambda: (INVOKE, struct.pack("<IIQ", 1, 0, 0), None), ["EPERM", "EINVAL", "EPIPE"], False),
        ("invoke_unmapped_args_pointer", "UNMAPPED_INVOKE", ["EFAULT"], True),
        ("invoke_null_struct", lambda: (INVOKE, None, 0), ["EFAULT"], True),
        ("init_create_null_struct", lambda: (INIT_CREATE, None, 0), ["EFAULT"], True),
        ("init_create_static_null_struct", lambda: (INIT_CREATE_STATIC, None, 0),
         ["EFAULT", "ENOMEM"], True),
        ("alloc_dma_buff_null_struct", lambda: (ALLOC_DMA_BUFF, None, 0), ["EFAULT"], True),
        ("mmap_null_struct", lambda: (MMAP, None, 0), ["EFAULT"], True),
        ("munmap_null_struct", lambda: (MUNMAP, None, 0), ["EFAULT"], True),
        ("mem_map_null_struct", lambda: (MEM_MAP, None, 0), ["EFAULT"], True),
        ("mem_unmap_null_struct", lambda: (MEM_UNMAP, None, 0), ["EFAULT"], True),
        ("set_option_null_struct", lambda: (SET_OPTION, None, 0), ["EFAULT"], True),
        ("get_dsp_info_null_struct", lambda: (GET_DSP_INFO, None, 0), ["EFAULT"], True),
        ("init_create_filelen_over_max",
         lambda: (INIT_CREATE, struct.pack("<IiIIQ", INIT_FILELEN_MAX + 1, -1, 0, 0, 0), None),
         ["EINVAL", "ECONNREFUSED"], False),
        ("init_create_invalid_filefd",
         lambda: (INIT_CREATE, struct.pack("<IiIIQ", 16, 9999, 0, 0, 0), None),
         ["EBADF", "EINVAL"], False),
        ("init_create_static_namelen_over_max",
         lambda: (INIT_CREATE_STATIC, struct.pack("<IIQ", 0xFFFFFFFF, 0, 0), None),
         ["EINVAL", "ENOMEM"], True),
        ("mmap_flags_zero", lambda: (MMAP, struct.pack("<iIQQQ", -1, 0, 0, 4096, 0), None),
         ["EINVAL"], True),
        ("mmap_user_vaddrin",
         lambda: (MMAP, struct.pack("<iIQQQ", -1, ADSP_MMAP_ADD_PAGES, 0x10000, 4096, 0), None),
         ["EINVAL"], True),
        ("munmap_never_mapped", lambda: (MUNMAP, struct.pack("<QQ", 0x10000, 4096), None),
         ["EINVAL"], True),
        ("mem_unmap_never_mapped",
         lambda: (MEM_UNMAP, struct.pack("<iiQQ5i4x", 0, -1, 0x10000, 4096, 0, 0, 0, 0, 0), None),
         ["EINVAL"], True),
        ("mem_map_invalid_fd",
         lambda: (MEM_MAP, struct.pack("<iiiIQQQi4i4x", 0, 9999, 0, 0, 0, 4096, 0, 0, 0, 0, 0, 0), None),
         ["EBADF", "EINVAL"], False),
        ("mem_map_non_dmabuf_fd", "NONDMABUF_MEMMAP", ["EINVAL", "EBADF"], False),
        ("get_dsp_info_attr_out_of_range",
         lambda: (GET_DSP_INFO, struct.pack("<IIIIIII", 0, MAX_DSP_ATTRIBUTES, 0, 0, 0, 0, 0), None),
         ["EOVERFLOW"], True),
        ("get_dsp_info_attr_max_u32",
         lambda: (GET_DSP_INFO, struct.pack("<IIIIIII", 0, 0xFFFFFFFF, 0, 0, 0, 0, 0), None),
         ["EOVERFLOW"], True),
        ("set_option_unknown_request",
         lambda: (SET_OPTION, struct.pack("<II6i", 99, 0, 0, 0, 0, 0, 0, 0), None), ["EINVAL"], True),
        ("set_option_reserved_nonzero",
         lambda: (SET_OPTION, struct.pack("<II6i", 1, 0, 1, 0, 0, 0, 0, 0), None), ["EINVAL"], True),
    ]


def open_node(node, budget):
    """Open node, retrying EBUSY for up to budget seconds.

    fastrpc_device_open() takes a compute-cb session with
    fastrpc_session_alloc() and returns -EBUSY while every session of the
    channel is held by another open file. That is the driver's contention
    outcome, so queue for a session; any other errno, or EBUSY for the
    whole budget, is reported to the caller.
    """
    deadline = time.monotonic() + budget
    while True:
        try:
            return os.open(node, os.O_RDWR)
        except OSError as exc:
            if exc.errno != errno.EBUSY or time.monotonic() >= deadline:
                raise
            time.sleep(0.02)


def child_run(node, spec, wfd, open_budget=0):
    """Run one probe in the child; write 'ret errno' to wfd."""
    fd = open_node(node, open_budget)
    keep = []
    if spec == "UNMAPPED_INVOKE":
        m, addr = unmapped_address()
        m.close()
        # sc: one input scalar, so the driver copies 1 argument from args
        data = struct.pack("<IIQ", 0x20, 1 << 16, addr)
        cmd, buf = INVOKE, ctypes.create_string_buffer(data, len(data))
        arg = ctypes.cast(buf, ctypes.c_void_p)
    elif spec == "NONDMABUF_MEMMAP":
        nfd = os.open("/dev/null", os.O_RDWR)
        keep.append(nfd)
        data = struct.pack("<iiiIQQQi4i4x", 0, nfd, 0, 0, 0, 4096, 0, 0, 0, 0, 0, 0)
        cmd, buf = MEM_MAP, ctypes.create_string_buffer(data, len(data))
        arg = ctypes.cast(buf, ctypes.c_void_p)
    else:
        cmd, data, raw = spec()
        if data is None:
            arg, buf = ctypes.c_void_p(raw), None
        else:
            buf = ctypes.create_string_buffer(data, len(data))
            arg = ctypes.cast(buf, ctypes.c_void_p)
    ret = libc.ioctl(fd, cmd, arg)
    err = ctypes.get_errno() if ret < 0 else 0
    os.write(wfd, ("%d %d" % (ret, err)).encode())
    os.close(fd)


def run_child(node, spec, timeout):
    r, w = os.pipe()
    pid = os.fork()
    if pid == 0:
        os.close(r)
        try:
            child_run(node, spec, w, timeout / 2.0)
            os._exit(0)
        except OSError as exc:
            os.write(w, ("open %d" % exc.errno).encode())
            os._exit(0)
        except BaseException:
            os._exit(99)
    os.close(w)
    deadline = time.monotonic() + timeout
    status = None
    while time.monotonic() < deadline:
        done, st = os.waitpid(pid, os.WNOHANG)
        if done:
            status = st
            break
        time.sleep(0.05)
    if status is None:
        os.kill(pid, signal.SIGKILL)
        reaped = False
        end = time.monotonic() + 5
        while time.monotonic() < end:
            done, _st = os.waitpid(pid, os.WNOHANG)
            if done:
                reaped = True
                break
            time.sleep(0.05)
        os.close(r)
        return ("HANG" if reaped else "HANG(unkillable)"), None
    ready, _, _ = select.select([r], [], [], 0)
    out = os.read(r, 64).decode() if ready else ""
    os.close(r)
    if os.WIFSIGNALED(status):
        return "SIGNAL%d" % os.WTERMSIG(status), None
    if not out:
        return "NORESULT", None
    return "OK", out.split()


def ename(num):
    return errno.errorcode.get(num, str(num))


def cmd_probe(node, timeout):
    bad = 0
    for name, spec, allowed, strict in probes():
        print("PROBE-START node=%s name=%s" % (node, name))
        sys.stdout.flush()
        state, res = run_child(node, spec, timeout)
        exp = "|".join(allowed)
        if state != "OK":
            verdict, got, reason = "FAIL", state, "probe did not complete"
        elif res[0] == "open":
            verdict, got, reason = "FAIL", "open:" + ename(int(res[1])), "fresh fd open failed"
        else:
            ret, err = int(res[0]), int(res[1])
            got = ename(err) if ret < 0 else "ACCEPTED(ret=%d)" % ret
            if ret >= 0:
                verdict, reason = "FAIL", "invalid request was accepted"
            elif ename(err) in allowed:
                verdict, reason = "PASS", "rejected as expected"
            elif strict:
                verdict, reason = "FAIL", "rejected with an errno the driver code does not return here"
            else:
                verdict, reason = "PASS", "rejected, errno differs from the usual one"
        if verdict == "FAIL":
            bad += 1
        print("PROBE node=%s name=%s expected=%s got=%s verdict=%s reason=%s"
              % (node, name, exp, got, verdict, reason))
        sys.stdout.flush()
    print("PROBE-SUMMARY node=%s probes=%d failed=%d" % (node, len(probes()), bad))
    return 1 if bad else 0


def cmd_control(node, timeout):
    spec = lambda: (GET_DSP_INFO, struct.pack("<IIIIIII", 0, 0, 0, 0, 0, 0, 0), None)  # noqa: E731
    state, res = run_child(node, spec, timeout)
    if state != "OK" or res[0] == "open":
        print("CONTROL node=%s verdict=FAIL got=%s" % (node, state if state != "OK" else "open-failed"))
        return 1
    ret, err = int(res[0]), int(res[1])
    if ret < 0 and err == errno.EOPNOTSUPP:
        # fastrpc_get_info_from_kernel returns -EOPNOTSUPP when the DSP image
        # answers DSP_UNSUPPORTED_API: the driver parsed and answered the
        # request, the firmware lacks the attribute query.
        print("CONTROL node=%s verdict=PASS got=EOPNOTSUPP note=driver answered, "
              "DSP attribute query unsupported by firmware" % node)
        return 0
    if ret < 0:
        print("CONTROL node=%s verdict=FAIL got=%s errno=%d ret=%d"
              % (node, ename(err), err, ret))
        return 1
    print("CONTROL node=%s verdict=PASS got=ret0" % node)
    return 0


def main(argv):
    if len(argv) >= 2 and argv[1] == "list":
        for p in probes():
            print(p[0])
        return 0
    if len(argv) < 3 or argv[1] not in ("probe", "control"):
        sys.stderr.write(__doc__)
        return 2
    timeout = 10.0
    if "--timeout" in argv:
        try:
            timeout = float(argv[argv.index("--timeout") + 1])
        except (IndexError, ValueError):
            sys.stderr.write("bad --timeout\n")
            return 2
    if argv[1] == "probe":
        return cmd_probe(argv[2], timeout)
    return cmd_control(argv[2], timeout)


if __name__ == "__main__":
    sys.exit(main(sys.argv))
