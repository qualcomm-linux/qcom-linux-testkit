#!/usr/bin/env python3
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
"""Memory-defect workloads for Valgrind memcheck validation.

QLI images ship valgrind but no compiler, so each defect is produced from
python3 ctypes calls into libc (and libstdc++ for the mismatched delete).
Every defect uses a distinctive heap block size so the memcheck report can be
matched to the defect that caused it.  Run under PYTHONMALLOC=malloc so that
python's own allocations do not hide behind its arena allocator.

usage: valgrind_workload.py MODE | list | sizes
exit:  0 workload ran, 2 workload error, 3 required library missing (SKIP)
"""
import ctypes
import mmap
import os
import sys

SZ_LEAK = 4093
SZ_RW = 4091
SZ_DFREE = 4089
SZ_MISMATCH = 4087
SZ_ARRAY_N = 1021          # ints -> 4084 bytes
SZ_ARRAY = SZ_ARRAY_N * 4
SZ_UAF = 4081
SZ_REACH = 4079
SZ_UNINIT = 4077
SZ_BADOFF = 4075
SZ_INDIRECT_A = 4073
SZ_INDIRECT_B = 4057


class Rec(ctypes.Structure):
    _pack_ = 1
    _fields_ = [("hdr", ctypes.c_char * 4079), ("tail", ctypes.c_uint32)]


SZ_STRUCT = ctypes.sizeof(Rec)   # 4083

SIZES = [SZ_LEAK, SZ_RW, SZ_DFREE, SZ_MISMATCH, SZ_STRUCT, SZ_ARRAY,
         SZ_UAF, SZ_REACH, SZ_UNINIT, SZ_BADOFF, SZ_INDIRECT_A,
         SZ_INDIRECT_B]

libc = ctypes.CDLL(None)
libc.malloc.restype = ctypes.c_size_t
libc.malloc.argtypes = [ctypes.c_size_t]
libc.free.restype = None
libc.free.argtypes = [ctypes.c_size_t]
libc.write.restype = ctypes.c_ssize_t
libc.write.argtypes = [ctypes.c_int, ctypes.c_size_t, ctypes.c_size_t]
libc.mmap.restype = ctypes.c_size_t
libc.mmap.argtypes = [ctypes.c_void_p, ctypes.c_size_t, ctypes.c_int,
                      ctypes.c_int, ctypes.c_int, ctypes.c_long]

KEEP = []   # holders that must stay reachable until exit


def alloc(size):
    p = libc.malloc(size)
    if not p:
        raise RuntimeError("malloc(%d) failed" % size)
    return p


def u8(addr):
    return ctypes.c_ubyte.from_address(addr)


def u32(addr):
    return ctypes.c_uint32.from_address(addr)


def scrub():
    """Overwrite dead stack so no stale raw pointer survives in a live frame."""
    buf = ctypes.create_string_buffer(4096)
    for _ in range(8):
        ctypes.memset(buf, 0, 4096)


def m_control():
    for size in SIZES:
        p = alloc(size)
        ctypes.memset(p, 0x5a, size)
        total = 0
        for off in (0, size // 2, size - 1):
            total += u8(p + off).value
        u8(p + size - 1).value = 1
        libc.free(p)
    q = alloc(SZ_STRUCT)
    rec = Rec.from_address(q)
    rec.tail = 7
    libc.free(q)
    a = alloc(SZ_ARRAY)
    arr = (ctypes.c_int * SZ_ARRAY_N).from_address(a)
    arr[0] = 1
    arr[SZ_ARRAY_N - 1] = 2
    libc.free(a)
    return SZ_LEAK


def leak_one(size):
    p = alloc(size)
    ctypes.memset(p, 0x11, size)
    del p


def m_leak():
    leak_one(SZ_LEAK)
    scrub()
    return SZ_LEAK


def m_leak_reachable():
    # The start pointer lives in an anonymous mapping that is never unmapped.
    # memcheck scans such client mappings as leak-check roots, so the block is
    # "still reachable" whatever the python version does with its own objects
    # (a pointer kept only inside a python object can be reported "possibly
    # lost" when the interpreter holds that object through interior pointers).
    p = alloc(SZ_REACH)
    root = libc.mmap(None, mmap.PAGESIZE, mmap.PROT_READ | mmap.PROT_WRITE,
                     mmap.MAP_PRIVATE | mmap.MAP_ANONYMOUS, -1, 0)
    if root in (None, 0, ctypes.c_size_t(-1).value):
        raise RuntimeError("mmap of the root page failed")
    ctypes.c_size_t.from_address(root).value = p
    KEEP.append(root)
    del p
    return SZ_REACH


def m_leak_indirect():
    a = alloc(SZ_INDIRECT_A)
    b = alloc(SZ_INDIRECT_B)
    ctypes.c_size_t.from_address(a).value = b
    del a, b
    scrub()
    return SZ_INDIRECT_A


def m_invalid_read():
    p = alloc(SZ_RW)
    ctypes.memset(p, 0, SZ_RW)
    u8(p + SZ_RW).value
    libc.free(p)
    return SZ_RW


def m_invalid_write():
    p = alloc(SZ_RW)
    u8(p + SZ_RW).value = 1
    libc.free(p)
    return SZ_RW


def m_double_free():
    p = alloc(SZ_DFREE)
    libc.free(p)
    libc.free(p)
    return SZ_DFREE


def m_mismatched():
    try:
        cxx = ctypes.CDLL("libstdc++.so.6")
        op_delete = cxx._ZdlPv
    except (OSError, AttributeError) as exc:
        print("WORKLOAD-UNAVAILABLE libstdc++.so.6: %s" % exc)
        sys.stdout.flush()
        os._exit(3)
    op_delete.restype = None
    op_delete.argtypes = [ctypes.c_size_t]
    p = alloc(SZ_MISMATCH)
    op_delete(p)
    return SZ_MISMATCH


def m_struct_overflow():
    p = alloc(SZ_STRUCT)
    rec = Rec.from_address(p)
    rec.tail = 1
    u32(p + ctypes.sizeof(Rec)).value = 2
    libc.free(p)
    return SZ_STRUCT


def m_array_overflow():
    p = alloc(SZ_ARRAY)
    arr = (ctypes.c_int * SZ_ARRAY_N).from_address(p)
    arr[SZ_ARRAY_N - 1] = 1
    u32(p + 4 * SZ_ARRAY_N).value = 2
    libc.free(p)
    return SZ_ARRAY


def m_array_underflow():
    p = alloc(SZ_ARRAY)
    arr = (ctypes.c_int * SZ_ARRAY_N).from_address(p)
    arr[0] = 1
    u32(p - 4).value = 2
    libc.free(p)
    return SZ_ARRAY


def m_use_after_free():
    p = alloc(SZ_UAF)
    ctypes.memset(p, 0, SZ_UAF)
    libc.free(p)
    u8(p).value
    return SZ_UAF


def m_uninit():
    p = alloc(SZ_UNINIT)
    fd = os.open(os.devnull, os.O_WRONLY)
    try:
        libc.write(fd, p, 16)
    finally:
        os.close(fd)
    libc.free(p)
    return SZ_UNINIT


def m_bad_free_offset():
    p = alloc(SZ_BADOFF)
    libc.free(p + 16)
    libc.free(p)
    return SZ_BADOFF


MODES = {
    "control": m_control,
    "leak": m_leak,
    "leak_reachable": m_leak_reachable,
    "leak_indirect": m_leak_indirect,
    "invalid_read": m_invalid_read,
    "invalid_write": m_invalid_write,
    "double_free": m_double_free,
    "mismatched": m_mismatched,
    "struct_overflow": m_struct_overflow,
    "array_overflow": m_array_overflow,
    "array_underflow": m_array_underflow,
    "use_after_free": m_use_after_free,
    "uninit": m_uninit,
    "bad_free_offset": m_bad_free_offset,
}


def main(argv):
    if len(argv) != 2:
        print("usage: valgrind_workload.py MODE|list|sizes", file=sys.stderr)
        return 2
    if argv[1] == "list":
        print(" ".join(sorted(MODES)))
        return 0
    if argv[1] == "sizes":
        print(" ".join(str(s) for s in SIZES))
        return 0
    func = MODES.get(argv[1])
    if func is None:
        print("unknown mode %s" % argv[1], file=sys.stderr)
        return 2
    try:
        size = func()
    except Exception as exc:  # report, never hide, a workload failure
        print("WORKLOAD-ERROR mode=%s: %r" % (argv[1], exc))
        sys.stdout.flush()
        return 2
    print("WORKLOAD-DONE mode=%s size=%d" % (argv[1], size))
    sys.stdout.flush()
    # skip interpreter finalisation: it would free the objects that keep the
    # "still reachable" block reachable and add unrelated frees.
    os._exit(0)


if __name__ == "__main__":
    sys.exit(main(sys.argv))
