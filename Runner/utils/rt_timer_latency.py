#!/usr/bin/env python3
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
"""SCHED_FIFO timer wakeup latency measurement for images without cyclictest.

Follows the cyclictest measurement loop (rt-tests src/cyclictest): every
measurement thread is a separate process pinned to one CPU, runs SCHED_FIFO,
sleeps to an absolute CLOCK_MONOTONIC deadline every interval and records how
late it woke up. Thread N runs on CPU N modulo the CPU list (cyclictest -a
CPUSET round-robin) at priority PRIORITY - N (cyclictest --priospread). Like
cyclictest it holds /dev/cpu_dma_latency at 0 during the run.

  probe   exit 0 when this client can run SCHED_FIFO threads here
  run     measure and write a JSON file in the cyclictest --json layout:
          return_code, num_threads, and per thread a microsecond histogram,
          cycles, min, max, avg and cpu

Without ctypes the sleep falls back to a relative sleep to the same deadline,
reported as "sleep": "relative" in the JSON file. Interpreter overhead is part
of every sample, so the values are an upper bound of the kernel latency.
Errors are printed to stderr and exit with status 1.
"""

import argparse
import gc
import json
import os
import sys
import time

CLOCK_MONOTONIC = 1
TIMER_ABSTIME = 1
MCL_CURRENT = 1
MCL_FUTURE = 2

try:
    import ctypes

    class Timespec(ctypes.Structure):
        """struct timespec for clock_nanosleep."""

        _fields_ = [("tv_sec", ctypes.c_long), ("tv_nsec", ctypes.c_long)]

    try:
        LIBC = ctypes.CDLL("libc.so.6", use_errno=True)
    except OSError:
        LIBC = ctypes.CDLL(None, use_errno=True)
except (ImportError, OSError):
    LIBC = None


def parse_cpus(text):
    """Expand a Linux CPU list such as 0-3,6 into a sorted list."""
    cpus = set()
    for part in text.split(","):
        part = part.strip()
        if not part:
            continue
        if "-" in part:
            low, high = part.split("-", 1)
            low, high = int(low), int(high)
            if low > high:
                raise ValueError("bad CPU range " + part)
            cpus.update(range(low, high + 1))
        else:
            cpus.add(int(part))
    if not cpus:
        raise ValueError("empty CPU list")
    return sorted(cpus)


def sleep_until(deadline_ns):
    """Sleep to an absolute CLOCK_MONOTONIC deadline in nanoseconds."""
    if LIBC is not None:
        ts = Timespec(deadline_ns // 1000000000, deadline_ns % 1000000000)
        while True:
            rc = LIBC.clock_nanosleep(CLOCK_MONOTONIC, TIMER_ABSTIME,
                                      ctypes.byref(ts), None)
            if rc != 4:  # EINTR
                return rc
    remaining = deadline_ns - time.clock_gettime_ns(time.CLOCK_MONOTONIC)
    if remaining > 0:
        time.sleep(remaining / 1e9)
    return 0


def measure(cpu, priority, interval_ns, duration_ns, buckets, out_path):
    """Run one measurement thread in this process and write its statistics."""
    os.sched_setaffinity(0, {cpu})
    os.sched_setscheduler(0, os.SCHED_FIFO, os.sched_param(priority))
    if LIBC is not None:
        LIBC.mlockall(MCL_CURRENT | MCL_FUTURE)
    gc.disable()
    hist = [0] * buckets
    cycles = 0
    total = 0
    lat_min = None
    lat_max = 0
    now = time.clock_gettime_ns(time.CLOCK_MONOTONIC)
    end = now + duration_ns
    deadline = now + interval_ns
    while deadline <= end:
        rc = sleep_until(deadline)
        if rc:
            raise OSError(rc, "clock_nanosleep failed: " + os.strerror(rc))
        now = time.clock_gettime_ns(time.CLOCK_MONOTONIC)
        lat = (now - deadline) // 1000
        if lat < 0:
            lat = 0
        cycles += 1
        total += lat
        if lat_min is None or lat < lat_min:
            lat_min = lat
        if lat > lat_max:
            lat_max = lat
        if lat < buckets:
            hist[lat] += 1
        deadline += interval_ns
        # A wakeup later than a whole period skips the missed periods, as
        # cyclictest does, so one long stall counts once.
        while deadline < now:
            deadline += interval_ns
    stats = {
        "cpu": cpu,
        "priority": priority,
        "cycles": cycles,
        "min": lat_min if lat_min is not None else 0,
        "max": lat_max,
        "avg": (total / cycles) if cycles else 0.0,
        "histogram": {str(i): n for i, n in enumerate(hist) if n},
    }
    with open(out_path, "w", encoding="ascii") as handle:
        json.dump(stats, handle)


def write_json(path, return_code, threads, sleep_mode):
    """Write the cyclictest --json layout that lib_rt.sh parses."""
    with open(path, "w", encoding="ascii") as handle:
        handle.write("{\n")
        handle.write('  "file_version": 1,\n')
        handle.write('  "engine": "rt_timer_latency.py",\n')
        handle.write('  "sleep": "%s",\n' % sleep_mode)
        handle.write('  "return_code": %d,\n' % return_code)
        handle.write('  "num_threads": %d,\n' % len(threads))
        handle.write('  "thread": {\n')
        for index, stats in enumerate(threads):
            handle.write('    "%d": {\n' % index)
            handle.write('      "histogram": {')
            first = True
            for bucket in sorted(stats["histogram"], key=int):
                handle.write("%s\n        \"%s\": %d" % (
                    "" if first else ",", bucket, stats["histogram"][bucket]))
                first = False
            handle.write("\n      },\n")
            handle.write('      "cycles": %d,\n' % stats["cycles"])
            handle.write('      "min": %d,\n' % stats["min"])
            handle.write('      "max": %d,\n' % stats["max"])
            handle.write('      "avg": %.2f,\n' % stats["avg"])
            handle.write('      "cpu": %d,\n' % stats["cpu"])
            handle.write('      "node": 0\n')
            handle.write("    }%s\n" % ("" if index == len(threads) - 1 else ","))
        handle.write("  }\n}\n")


def run(args):
    """Fork one SCHED_FIFO process per thread, wait for all and report."""
    cpus = parse_cpus(args.cpus)
    nthreads = len(cpus) * args.threads_per_cpu
    if args.priority - nthreads + 1 < 1:
        print("priority %d is too low to spread over %d threads" %
              (args.priority, nthreads), file=sys.stderr)
        return 1
    scratch = args.json + ".parts"
    os.makedirs(scratch, exist_ok=True)
    dma_fd = None
    try:
        dma_fd = os.open("/dev/cpu_dma_latency", os.O_WRONLY)
        os.write(dma_fd, (0).to_bytes(4, "little"))
    except OSError as exc:
        print("warning: /dev/cpu_dma_latency not held at 0: %s" % exc,
              file=sys.stderr)
    children = []
    for index in range(nthreads):
        part = os.path.join(scratch, "thread-%d.json" % index)
        pid = os.fork()
        if pid == 0:
            code = 0
            try:
                measure(cpus[index % len(cpus)], args.priority - index,
                        args.interval_us * 1000, args.duration * 1000000000,
                        args.histogram, part)
            except Exception as exc:  # pylint: disable=broad-except
                print("thread %d on CPU %d: %s" %
                      (index, cpus[index % len(cpus)], exc), file=sys.stderr)
                code = 1
            sys.stderr.flush()
            os._exit(code)
        children.append((pid, part))
    return_code = 0
    threads = []
    for pid, part in children:
        _, status = os.waitpid(pid, 0)
        if not os.WIFEXITED(status) or os.WEXITSTATUS(status) != 0:
            return_code = 1
            continue
        with open(part, encoding="ascii") as handle:
            threads.append(json.load(handle))
    if dma_fd is not None:
        os.close(dma_fd)
    if len(threads) != nthreads:
        return_code = 1
    write_json(args.json, return_code, threads,
               "absolute" if LIBC is not None else "relative")
    return return_code


def probe():
    """Check SCHED_FIFO, affinity and the monotonic clock in a child."""
    if not hasattr(os, "sched_setscheduler") or \
            not hasattr(time, "clock_gettime_ns"):
        print("python3 lacks os.sched_setscheduler or time.clock_gettime_ns",
              file=sys.stderr)
        return 1
    pid = os.fork()
    if pid == 0:
        try:
            os.sched_setscheduler(0, os.SCHED_FIFO, os.sched_param(1))
        except OSError as exc:
            print("SCHED_FIFO is not permitted: %s" % exc, file=sys.stderr)
            os._exit(1)
        os._exit(0)
    _, status = os.waitpid(pid, 0)
    return 0 if os.WIFEXITED(status) and os.WEXITSTATUS(status) == 0 else 1


def main():
    """Parse the command line and dispatch."""
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = parser.add_subparsers(dest="cmd")
    sub.add_parser("probe")
    run_parser = sub.add_parser("run")
    run_parser.add_argument("--cpus", required=True)
    run_parser.add_argument("--threads-per-cpu", type=int, default=1)
    run_parser.add_argument("--priority", type=int, default=95)
    run_parser.add_argument("--interval-us", type=int, default=1000)
    run_parser.add_argument("--duration", type=int, required=True,
                            help="seconds")
    run_parser.add_argument("--histogram", type=int, default=1000,
                            help="microsecond buckets")
    run_parser.add_argument("--json", required=True)
    args = parser.parse_args()
    if args.cmd == "probe":
        return probe()
    if args.cmd == "run":
        if args.threads_per_cpu < 1 or args.interval_us < 50 or \
                args.duration < 1 or args.histogram < 1:
            print("invalid run arguments", file=sys.stderr)
            return 1
        try:
            return run(args)
        except (OSError, ValueError) as exc:
            print(str(exc), file=sys.stderr)
            return 1
    parser.print_help(sys.stderr)
    return 1


if __name__ == "__main__":
    sys.exit(main())
