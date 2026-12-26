#!/usr/bin/env python3
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

"""Repeated DMA-BUF heap allocation cycles with latency samples.

Each cycle allocates --size bytes from --heap with DMA_HEAP_IOCTL_ALLOC,
checks that the new buffer reads back zero, writes a pattern derived from
--id and the cycle number through a shared mapping inside DMA_BUF_IOCTL_SYNC
brackets, reads it back, then unmaps and closes the buffer. The ioctl time of
every allocation is appended in nanoseconds to --latency-out. The client runs
--cycles cycles, or until --stop-file exists or --duration seconds passed when
--cycles is 0, and writes one line to --result:
"ok cycles=N" or "fail cycles=N failures=F first=<reason>".
The first cycle that completes writes --ready when it is given.
Exit status: 0 for no failure, 1 for a failed cycle, 2 for a usage error or
an absent heap. The DMA-HEAP and DMA-BUF UAPI calls come from
dmabuf_heap_runner.py in the same directory.
"""

import argparse
import mmap
import os
import stat
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import dmabuf_heap_runner as heap  # noqa: E402


# run_cycle(heap_fd, length, pattern)
# Runs one allocation cycle and returns the allocation ioctl time in ns.
# Raises RuntimeError or OSError when the cycle fails; it releases the
# mapping and buffer fd on every path.
def run_cycle(heap_fd, length, pattern):
    buffer_fd = -1
    mapping = None
    try:
        start = time.monotonic_ns()
        buffer_fd = heap.allocate_buffer(heap_fd, length)
        elapsed = time.monotonic_ns() - start
        mapping = mmap.mmap(buffer_fd, length, flags=mmap.MAP_SHARED,
                            prot=mmap.PROT_READ | mmap.PROT_WRITE)
        heap.sync_buffer(buffer_fd, heap.DMA_BUF_SYNC_READ)
        zero = mapping[:] == bytes(length)
        heap.sync_buffer(buffer_fd, heap.DMA_BUF_SYNC_READ | heap.DMA_BUF_SYNC_END)
        if not zero:
            raise RuntimeError("new-buffer-not-zeroed")
        heap.sync_buffer(buffer_fd, heap.DMA_BUF_SYNC_WRITE)
        mapping[:] = pattern
        heap.sync_buffer(buffer_fd, heap.DMA_BUF_SYNC_WRITE | heap.DMA_BUF_SYNC_END)
        heap.sync_buffer(buffer_fd, heap.DMA_BUF_SYNC_READ)
        intact = mapping[:] == pattern
        heap.sync_buffer(buffer_fd, heap.DMA_BUF_SYNC_READ | heap.DMA_BUF_SYNC_END)
        if not intact:
            raise RuntimeError("readback-mismatch-at-" + str(heap.first_mismatch(pattern, mapping[:])))
        return elapsed
    finally:
        if mapping is not None:
            mapping.close()
        if buffer_fd >= 0:
            os.close(buffer_fd)


def main(arguments):
    parser = argparse.ArgumentParser(description="Cycle DMA-BUF heap allocations")
    parser.add_argument("--heap", required=True)
    parser.add_argument("--size", type=int, required=True)
    parser.add_argument("--id", type=int, default=0)
    parser.add_argument("--cycles", type=int, default=0)
    parser.add_argument("--duration", type=int, default=0)
    parser.add_argument("--stop-file", default="")
    parser.add_argument("--latency-out", default="")
    parser.add_argument("--ready", default="")
    parser.add_argument("--result", required=True)
    args = parser.parse_args(arguments)

    def finish(line, status):
        with open(args.result, "w", encoding="utf-8") as handle:
            handle.write(line + "\n")
        return status

    if (args.size <= 0 or args.size % mmap.PAGESIZE or args.size > heap.MAX_ALLOCATION_BYTES or
            args.cycles < 0 or args.duration < 0 or
            (args.cycles == 0 and args.duration == 0 and not args.stop_file)):
        return finish("usage size=%d cycles=%d duration=%d" % (args.size, args.cycles, args.duration), 2)
    if not os.path.exists(args.heap) or not stat.S_ISCHR(os.stat(args.heap).st_mode):
        return finish("absent heap=" + args.heap, 2)

    pattern = bytes(((args.id * 53 + offset) & 0xFF) for offset in range(256)) * (args.size // 256)
    latency = open(args.latency_out, "a", encoding="utf-8") if args.latency_out else None
    heap_fd = os.open(args.heap, os.O_RDWR | getattr(os, "O_CLOEXEC", 0))
    end = time.monotonic() + args.duration if args.duration else None
    cycles = 0
    failures = 0
    first = ""
    try:
        while True:
            if args.cycles and cycles >= args.cycles:
                break
            if not args.cycles:
                if end is not None and time.monotonic() >= end:
                    break
                if args.stop_file and os.path.exists(args.stop_file):
                    break
            cycles += 1
            try:
                elapsed = run_cycle(heap_fd, args.size, pattern)
            except (OSError, RuntimeError) as error:
                failures += 1
                if not first:
                    first = "cycle-%d:%s" % (cycles, heap.report_value(error).replace(" ", "-"))
                time.sleep(0.05)
                continue
            if latency is not None:
                latency.write("%d\n" % elapsed)
            if args.ready and cycles - failures == 1:
                open(args.ready, "w", encoding="utf-8").close()
    finally:
        os.close(heap_fd)
        if latency is not None:
            latency.close()
    if failures:
        return finish("fail cycles=%d failures=%d first=%s" % (cycles, failures, first), 1)
    return finish("ok cycles=%d" % cycles, 0)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
