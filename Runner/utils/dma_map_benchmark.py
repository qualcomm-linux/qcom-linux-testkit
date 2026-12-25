#!/usr/bin/env python3
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
"""Drive the kernel DMA map benchmark debugfs ioctl.

The kernel driver (kernel/dma/map_benchmark.c, CONFIG_DMA_MAP_BENCHMARK)
exposes <debugfs>/dma_map_benchmark for the one device bound to it. One
DMA_MAP_BENCHMARK ioctl runs the benchmark threads for --seconds and returns
the average and standard deviation of dma_map and dma_unmap latency in units
of 100 ns in struct map_benchmark (include/uapi/linux/map_benchmark.h).

The client prints one line of key=value pairs and exits 0 whenever the ioctl
was issued, even when it failed (rc=-1 and the errno are reported), so the
caller can log and judge every outcome. Exit 2 is a usage error, exit 3 means
the debugfs node cannot be opened.
"""
import argparse
import errno
import fcntl
import os
import struct
import sys

# struct map_benchmark: 4 x u64 results, 7 x 32-bit parameters, map_mode,
# expansion[75]. Kernels without map_mode carry expansion[76], same size.
FMT = "=QQQQIIiIIIIB75s"
SIZE = struct.calcsize(FMT)
IOC_READ = 2
IOC_WRITE = 1


def ioc_rw(nr, size):
    return ((IOC_READ | IOC_WRITE) << 30) | (size << 16) | (ord("d") << 8) | nr


DMA_MAP_BENCHMARK = ioc_rw(1, SIZE)
DIRS = {"bidirectional": 0, "to-device": 1, "from-device": 2}
MODES = {"single": 0, "sg": 1}


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--node-path", required=True,
                    help="debugfs dma_map_benchmark file")
    ap.add_argument("--threads", type=int, default=1)
    ap.add_argument("--seconds", type=int, default=1)
    ap.add_argument("--node", type=int, default=-1)
    ap.add_argument("--dma-bits", type=int, default=32)
    ap.add_argument("--dir", choices=sorted(DIRS), default="bidirectional")
    ap.add_argument("--trans-ns", type=int, default=0)
    ap.add_argument("--granule", type=int, default=1)
    ap.add_argument("--mode", choices=sorted(MODES), default="single")
    ap.add_argument("--raw-dir", type=int, default=None,
                    help="send this numeric direction (negative tests)")
    ap.add_argument("--raw-mode", type=int, default=None,
                    help="send this numeric map_mode (negative tests)")
    ap.add_argument("--print-size", action="store_true")
    try:
        args = ap.parse_args()
    except SystemExit as exc:
        sys.exit(2 if exc.code else 0)
    if args.print_size:
        print("size=%d ioctl=0x%x" % (SIZE, DMA_MAP_BENCHMARK))
        return 0
    try:
        fd = os.open(args.node_path, os.O_RDWR)
    except OSError as exc:
        print("open_failed=%s errno=%d" % (args.node_path, exc.errno))
        return 3
    mode = MODES[args.mode] if args.raw_mode is None else args.raw_mode
    direction = DIRS[args.dir] if args.raw_dir is None else args.raw_dir
    buf = bytearray(struct.pack(
        FMT, 0, 0, 0, 0, args.threads, args.seconds, args.node,
        args.dma_bits, direction, args.trans_ns, args.granule,
        mode, b"\0" * 75))
    rc = 0
    err = 0
    try:
        fcntl.ioctl(fd, DMA_MAP_BENCHMARK, buf, True)
    except OSError as exc:
        rc = -1
        err = exc.errno
    finally:
        os.close(fd)
    res = struct.unpack(FMT, bytes(buf))
    print("rc=%d errno=%d errname=%s map_100ns=%d map_stddev=%d "
          "unmap_100ns=%d unmap_stddev=%d threads=%d seconds=%d granule=%d "
          "dma_bits=%d dir=%s"
          % (rc, err, errno.errorcode.get(err, "0") if err else "0",
             res[0], res[1], res[2], res[3], args.threads, args.seconds,
             args.granule, args.dma_bits, args.dir))
    return 0


if __name__ == "__main__":
    sys.exit(main())
