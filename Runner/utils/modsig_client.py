#!/usr/bin/env python3
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
"""Module signature helper for the Module_Signature_* suites.

Builds unsigned or damaged copies of an installed kernel module and loads
them with finit_module(2) so that the exact errno of the kernel's signature
check (kernel/module/signing.c) is visible. Standard library only.

Usage:
  modsig_client.py info FILE
  modsig_client.py make VARIANT SRC DST    (strip|tamper|badlen|marker-only|garbage)
  modsig_client.py load FILE [REPEAT]
  modsig_client.py loadmany FILE...        (one thread per FILE, released together)
  modsig_client.py unload NAME

Exit status: 0 success, 1 operation failed, 2 usage, 3 variant not
applicable (source module is unsigned), 77 platform unsupported.
"""
import ctypes
import errno
import os
import platform
import struct
import subprocess
import sys
import time

MARKER = b"~Module signature appended~\n"
MS_LEN = 12  # struct module_signature: u8 x5 + pad[3]... see signing code

FINIT = {"aarch64": 273, "x86_64": 313, "armv7l": 379, "armv8l": 379, "riscv64": 273}
DELETE = {"aarch64": 106, "x86_64": 176, "armv7l": 129, "armv8l": 129, "riscv64": 106}


def read_plain(path):
    """Return (payload bytes, compression name); decompress by suffix."""
    with open(path, "rb") as fh:
        data = fh.read()
    try:
        if path.endswith(".gz"):
            import gzip
            return gzip.decompress(data), "gz"
        if path.endswith(".xz"):
            import lzma
            return lzma.decompress(data), "xz"
    except Exception as exc:  # ImportError, gzip.BadGzipFile, lzma.LZMAError
        raise RuntimeError("cannot decompress %s: %s" % (path, exc))
    if path.endswith(".zst"):
        proc = subprocess.run(["zstd", "-dc", path], stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, check=False)
        if proc.returncode != 0:
            raise RuntimeError("zstd -dc failed for %s" % path)
        return proc.stdout, "zst"
    return data, "none"


def sig_layout(data):
    """Return (payload_len, sig_len) when a signature trailer exists, else None."""
    if not data.endswith(MARKER):
        return None
    body = data[:-len(MARKER)]
    if len(body) < MS_LEN:
        return None
    sig_len = struct.unpack(">I", body[-4:])[0]
    if sig_len + MS_LEN > len(body):
        return None
    return len(body) - MS_LEN - sig_len, sig_len


def cmd_info(path):
    data, comp = read_plain(path)
    lay = sig_layout(data)
    print("elf=%d signed=%d sig_len=%d compression=%s size=%d" % (
        1 if data[:4] == b"\x7fELF" else 0, 1 if lay else 0,
        lay[1] if lay else 0, comp, len(data)))
    return 0


def cmd_make(variant, src, dst):
    data, _ = read_plain(src)
    lay = sig_layout(data)
    if variant == "strip":
        out = data[:lay[0]] if lay else data
    elif variant == "tamper":
        if not lay:
            print("source module is unsigned, nothing to tamper")
            return 3
        buf = bytearray(data)
        pos = 12  # EI_PAD byte: ignored by the ELF loader, still changes the digest
        buf[pos] ^= 0xFF
        out = bytes(buf)
    elif variant == "badlen":
        if not lay:
            print("source module is unsigned, no signature length to corrupt")
            return 3
        buf = bytearray(data)
        off = len(data) - len(MARKER) - 4
        buf[off:off + 4] = struct.pack(">I", 0x7FFFFFFF)
        out = bytes(buf)
    elif variant == "marker-only":
        out = b"\0\0\0\0" + MARKER
    elif variant == "garbage":
        out = b"not an ELF object\n" * 8 + MARKER[:10]
    else:
        print("unknown variant %s" % variant)
        return 2
    with open(dst, "wb") as fh:
        fh.write(out)
    print("variant=%s size=%d source_signed=%d" % (variant, len(out), 1 if lay else 0))
    return 0


def libc():
    lib = ctypes.CDLL(None, use_errno=True)
    lib.syscall.restype = ctypes.c_long
    return lib


def cmd_load(path, repeat):
    mach = platform.machine()
    if mach not in FINIT:
        print("unsupported machine %s" % mach)
        return 77
    lib = libc()
    name = os.path.basename(path).split(".")[0].replace("-", "_")
    for idx in range(1, repeat + 1):
        fd = os.open(path, os.O_RDONLY)
        try:
            t0 = time.perf_counter_ns()
            rc = lib.syscall(FINIT[mach], fd, b"", 0)
            ns = time.perf_counter_ns() - t0
            err = ctypes.get_errno() if rc != 0 else 0
        finally:
            os.close(fd)
        print("attempt=%d rc=%d errno=%d err=%s ns=%d" % (
            idx, rc, err, errno.errorcode.get(err, "OK") if err else "OK", ns))
        if rc == 0 and idx < repeat:
            unload(lib, mach, name)
    return 0


def cmd_loadmany(files):
    import threading
    mach = platform.machine()
    if mach not in FINIT:
        print("unsupported machine %s" % mach)
        return 77
    lib = libc()
    barrier = threading.Barrier(len(files))
    results = [None] * len(files)

    def work(idx, path):
        fd = os.open(path, os.O_RDONLY)
        try:
            barrier.wait(timeout=30)
            t0 = time.perf_counter_ns()
            rc = lib.syscall(FINIT[mach], fd, b"", 0)
            ns = time.perf_counter_ns() - t0
            err = ctypes.get_errno() if rc != 0 else 0
            results[idx] = (rc, err, ns)
        except (OSError, threading.BrokenBarrierError) as exc:
            results[idx] = (-1, getattr(exc, "errno", None) or errno.EIO, 0)
        finally:
            os.close(fd)

    threads = [threading.Thread(target=work, args=(i, f)) for i, f in enumerate(files)]
    for thr in threads:
        thr.start()
    for thr in threads:
        thr.join()
    for idx, res in enumerate(results):
        rc, err, ns = res if res else (-1, errno.EIO, 0)
        print("worker=%d rc=%d errno=%d err=%s ns=%d" % (
            idx, rc, err, errno.errorcode.get(err, "OK") if err else "OK", ns))
    return 0


def unload(lib, mach, name):
    rc = lib.syscall(DELETE[mach], name.encode(), 0o4000, 0)  # O_NONBLOCK
    return 0 if rc == 0 else ctypes.get_errno()


def cmd_unload(name):
    mach = platform.machine()
    if mach not in DELETE:
        print("unsupported machine %s" % mach)
        return 77
    err = unload(libc(), mach, name)
    print("unload name=%s errno=%d err=%s" % (name, err, errno.errorcode.get(err, "OK") if err else "OK"))
    return 0 if err in (0, errno.ENOENT) else 1


def main(argv):
    try:
        if len(argv) >= 3 and argv[1] == "info":
            return cmd_info(argv[2])
        if len(argv) == 5 and argv[1] == "make":
            return cmd_make(argv[2], argv[3], argv[4])
        if len(argv) in (3, 4) and argv[1] == "load":
            return cmd_load(argv[2], int(argv[3]) if len(argv) == 4 else 1)
        if len(argv) >= 3 and argv[1] == "loadmany":
            return cmd_loadmany(argv[2:])
        if len(argv) == 3 and argv[1] == "unload":
            return cmd_unload(argv[2])
    except (OSError, RuntimeError, ValueError) as exc:
        print("error: %s" % exc)
        return 1
    print(__doc__)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
