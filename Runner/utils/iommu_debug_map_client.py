#!/usr/bin/env python3
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
"""Time map and unmap writes to the iommu-debug test nodes of one attached client.

  --node-dir DIR --iova HEX --phys HEX --size HEX --count N --samples N [--warmup N]

Each sample maps COUNT consecutive regions of SIZE bytes from IOVA and then
unmaps them, timing both loops with time.perf_counter_ns(). One line per sample:
  SAMPLE size=<bytes> map_us=<per op> unmap_us=<per op>
Warm-up samples are run first and not printed. A refused write stops the run
after unmapping what was mapped and exits 1 with an ERROR line.
"""
import argparse
import os
import sys
import time


def put(path, text):
    fd = os.open(path, os.O_WRONLY)
    try:
        os.write(fd, (text + "\n").encode())
    finally:
        os.close(fd)


def one_sample(node_dir, iova, phys, size, count):
    map_path = os.path.join(node_dir, "map")
    unmap_path = os.path.join(node_dir, "unmap")
    done = 0
    err = None
    t0 = time.perf_counter_ns()
    try:
        for i in range(count):
            put(map_path, "0x%x,0x%x,0x%x,1" % (iova + i * size, phys, size))
            done += 1
    except OSError as exc:
        err = "map %d of %d failed: %s" % (done, count, exc)
    t1 = time.perf_counter_ns()
    undone = 0
    try:
        for i in range(done):
            put(unmap_path, "0x%x,0x%x" % (iova + i * size, size))
            undone += 1
    except OSError as exc:
        err = (err or "") + " unmap %d of %d failed: %s" % (undone, done, exc)
    t2 = time.perf_counter_ns()
    if err:
        return None, err
    return ((t1 - t0) / 1000.0 / count, (t2 - t1) / 1000.0 / count), None


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--node-dir", required=True)
    ap.add_argument("--iova", required=True)
    ap.add_argument("--phys", required=True)
    ap.add_argument("--size", required=True)
    ap.add_argument("--count", type=int, required=True)
    ap.add_argument("--samples", type=int, required=True)
    ap.add_argument("--warmup", type=int, default=1)
    a = ap.parse_args()
    iova, phys, size = int(a.iova, 0), int(a.phys, 0), int(a.size, 0)
    for n in range(a.warmup + a.samples):
        res, err = one_sample(a.node_dir, iova, phys, size, a.count)
        if err:
            print("ERROR size=0x%x sample=%d %s" % (size, n, err))
            return 1
        if n >= a.warmup:
            print("SAMPLE size=%d map_us=%.3f unmap_us=%.3f" % (size, res[0], res[1]))
    return 0


if __name__ == "__main__":
    sys.exit(main())
