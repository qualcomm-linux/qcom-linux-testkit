#!/usr/bin/env python3
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

"""Boundary and exhaustion checks for one DMA-BUF heap.

errno --heap H --case C [--size BYTES]
    Issue one DMA_HEAP_IOCTL_ALLOC that drivers/dma-buf/dma-heap.c or the
    heap must reject and print "case=C errno=<name>". Cases: zero-length,
    nonzero-fd, bad-fd-flags, bad-heap-flags, unknown-ioctl and oversize
    (--size bytes, larger than the heap can hold). Exit status 0 when the call
    failed, 1 when it unexpectedly returned a buffer (which is released).

exhaust --heap H --size BYTES --max N --result FILE
    Allocate BYTES buffers until the heap refuses one or N are held. Every
    buffer must read back zero, then gets its own pattern; after the last
    allocation every buffer is read back, so overlapping or aliased buffers
    are detected. All buffers are then released. FILE gets one line:
    "allocated=N stop=<errno|max> verified=N" or "fail allocated=N reason=R".
    Exit status 0 when every held buffer was intact, 1 otherwise.

The UAPI calls come from dmabuf_heap_runner.py in the same directory.
"""

import argparse
import errno
import fcntl
import mmap
import os
import struct
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import dmabuf_heap_runner as heap  # noqa: E402


# raw_alloc(heap_fd, length, fd_value, fd_flags, heap_flags, request)
# Issue DMA_HEAP_IOCTL_ALLOC (or REQUEST) with explicit fields and return the
# new fd. Raises OSError with the kernel errno.
def raw_alloc(heap_fd, length, fd_value, fd_flags, heap_flags, request=None):
    data = bytearray(struct.pack(heap.DMA_HEAP_ALLOCATION_FORMAT, length, fd_value, fd_flags, heap_flags))
    fcntl.ioctl(heap_fd, request if request is not None else heap.DMA_HEAP_IOCTL_ALLOC, data, True)
    return struct.unpack(heap.DMA_HEAP_ALLOCATION_FORMAT, data)[1]


def errno_case(args):
    flags = os.O_RDWR | getattr(os, "O_CLOEXEC", 0)
    page = mmap.PAGESIZE
    calls = {
        "zero-length": (0, 0, flags, 0, None),
        "nonzero-fd": (page, 3, flags, 0, None),
        "bad-fd-flags": (page, 0, flags | os.O_NONBLOCK, 0, None),
        "bad-heap-flags": (page, 0, flags, 1, None),
        "oversize": (args.size, 0, flags, 0, None),
        # Command number 1 is past the single DMA_HEAP_IOCTL_ALLOC entry.
        "unknown-ioctl": (page, 0, flags, 0, heap.DMA_HEAP_IOCTL_ALLOC + 1),
    }
    if args.case not in calls or (args.case == "oversize" and args.size <= 0):
        print("case=%s errno=usage" % args.case)
        return 2
    length, fd_value, fd_flags, heap_flags, request = calls[args.case]
    heap_fd = os.open(args.heap, os.O_RDWR | getattr(os, "O_CLOEXEC", 0))
    try:
        new_fd = raw_alloc(heap_fd, length, fd_value, fd_flags, heap_flags, request)
    except OSError as error:
        print("case=%s errno=%s" % (args.case, errno.errorcode.get(error.errno, str(error.errno))))
        return 0
    finally:
        os.close(heap_fd)
    os.close(new_fd)
    print("case=%s errno=none allocated" % args.case)
    return 1


def exhaust(args):
    pattern_unit = 4096
    heap_fd = os.open(args.heap, os.O_RDWR | getattr(os, "O_CLOEXEC", 0))
    held = []
    stop = "max"
    reason = ""
    try:
        while len(held) < args.max:
            try:
                buffer_fd = heap.allocate_buffer(heap_fd, args.size)
            except OSError as error:
                stop = errno.errorcode.get(error.errno, str(error.errno))
                break
            mapping = mmap.mmap(buffer_fd, args.size, flags=mmap.MAP_SHARED,
                                prot=mmap.PROT_READ | mmap.PROT_WRITE)
            held.append((buffer_fd, mapping))
            heap.sync_buffer(buffer_fd, heap.DMA_BUF_SYNC_READ)
            zero = mapping[:] == bytes(args.size)
            heap.sync_buffer(buffer_fd, heap.DMA_BUF_SYNC_READ | heap.DMA_BUF_SYNC_END)
            if not zero:
                reason = "buffer-%d-not-zeroed" % len(held)
                break
            marker = struct.pack("=II", 0x434D4121, len(held)) * (pattern_unit // 8)
            heap.sync_buffer(buffer_fd, heap.DMA_BUF_SYNC_WRITE)
            mapping[:] = marker * (args.size // pattern_unit)
            heap.sync_buffer(buffer_fd, heap.DMA_BUF_SYNC_WRITE | heap.DMA_BUF_SYNC_END)
        verified = 0
        if not reason:
            for index, (buffer_fd, mapping) in enumerate(held, 1):
                marker = struct.pack("=II", 0x434D4121, index) * (pattern_unit // 8)
                heap.sync_buffer(buffer_fd, heap.DMA_BUF_SYNC_READ)
                intact = mapping[:] == marker * (args.size // pattern_unit)
                heap.sync_buffer(buffer_fd, heap.DMA_BUF_SYNC_READ | heap.DMA_BUF_SYNC_END)
                if not intact:
                    reason = "buffer-%d-changed-while-%d-held" % (index, len(held))
                    break
                verified += 1
    finally:
        for buffer_fd, mapping in held:
            mapping.close()
            os.close(buffer_fd)
        os.close(heap_fd)
    with open(args.result, "w", encoding="utf-8") as handle:
        if reason:
            handle.write("fail allocated=%d reason=%s\n" % (len(held), reason))
        else:
            handle.write("allocated=%d stop=%s verified=%d\n" % (len(held), stop, verified))
    return 1 if reason else 0


def main(arguments):
    parser = argparse.ArgumentParser(description="DMA-BUF heap boundary checks")
    sub = parser.add_subparsers(dest="command", required=True)
    one = sub.add_parser("errno")
    one.add_argument("--heap", required=True)
    one.add_argument("--case", required=True)
    one.add_argument("--size", type=int, default=0)
    many = sub.add_parser("exhaust")
    many.add_argument("--heap", required=True)
    many.add_argument("--size", type=int, required=True)
    many.add_argument("--max", type=int, required=True)
    many.add_argument("--result", required=True)
    args = parser.parse_args(arguments)
    if args.command == "errno":
        return errno_case(args)
    if args.size <= 0 or args.size % 4096 or args.max < 1:
        print("exhaust needs a positive 4 KiB-multiple --size and --max >= 1", file=sys.stderr)
        return 2
    return exhaust(args)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
