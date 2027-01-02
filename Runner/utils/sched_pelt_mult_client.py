#!/usr/bin/env python3
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
"""Workloads of the Sched_PELT_Multiplier_* suites. Prints key=value lines.

ramp     pinned CPU-bound task; time from the first spin to the cpufreq
         policy of that CPU reaching a fraction of its range.
migrate  CPU-bound task started on the smallest-capacity CPU, affinity then
         widened; time until it runs on a higher-capacity CPU.

Exit codes: 0 measured, 3 evidence unavailable (reason=...), 1 error.
"""
import argparse
import os
import sys
import time

ROOT = "/sys/devices/system/cpu"


def out(key, value):
    print("%s=%s" % (key, value))


def unavailable(reason):
    out("reason", reason)
    return 3


def fail(reason):
    out("reason", reason)
    return 1


def read_text(path):
    try:
        with open(path) as handle:
            return handle.read().strip()
    except (OSError, ValueError):
        return None


def read_int(path):
    text = read_text(path)
    try:
        return int(text)
    except (TypeError, ValueError):
        return None


def current_cpu():
    """CPU the calling thread last ran on: field 39 of /proc/thread-self/stat."""
    try:
        with open("/proc/thread-self/stat") as handle:
            data = handle.read()
    except OSError:
        return -1
    rest = data[data.rfind(")") + 2:].split()
    try:
        return int(rest[36])
    except (IndexError, ValueError):
        return -1


def settle_low(freq_path, floor, cooldown_ms):
    """Idle until the frequency sits at the policy floor or the cooldown ends."""
    deadline = time.monotonic() + cooldown_ms / 1000.0
    while time.monotonic() < deadline:
        cur = read_int(freq_path)
        if cur is not None and cur <= floor:
            return cur
        time.sleep(0.02)
    return read_int(freq_path)


def cmd_ramp(args):
    base = "%s/cpu%d/cpufreq" % (args.root, args.cpu)
    gov = read_text(base + "/scaling_governor")
    if gov is None:
        return unavailable("%s/scaling_governor missing (no cpufreq policy on cpu%d)" % (base, args.cpu))
    out("governor", gov)
    if gov != "schedutil":
        return unavailable("cpu%d governor is %s: only schedutil follows PELT utilisation" % (args.cpu, gov))
    fmin = read_int(base + "/scaling_min_freq")
    fmax = read_int(base + "/scaling_max_freq")
    freq_path = base + "/scaling_cur_freq"
    if fmin is None or fmax is None or read_int(freq_path) is None:
        return unavailable("cpufreq min/max/cur not readable below %s" % base)
    if fmax <= fmin:
        return unavailable("scaling_min_freq %d >= scaling_max_freq %d: no range to ramp" % (fmin, fmax))
    target = fmin + int((fmax - fmin) * args.fraction)
    os.sched_setaffinity(0, {args.cpu})
    start = settle_low(freq_path, fmin + (fmax - fmin) // 20, args.cooldown_ms)
    out("cpu", args.cpu)
    out("freq_min_khz", fmin)
    out("freq_max_khz", fmax)
    out("freq_target_khz", target)
    out("freq_start_khz", start)
    if start is None or start >= target:
        return unavailable("cpu%d did not fall below the target %d kHz in %d ms of idle (start %s)" % (args.cpu, target, args.cooldown_ms, start))
    t0 = time.monotonic_ns()
    limit = t0 + args.timeout_ms * 1000000
    samples = 0
    last = start
    hit = None
    while True:
        now = time.monotonic_ns()
        if now > limit:
            break
        cur = read_int(freq_path)
        samples += 1
        if cur is not None:
            last = cur
            if cur >= target:
                hit = now
                break
    out("samples", samples)
    out("freq_end_khz", last)
    out("end_cpu", current_cpu())
    if hit is None:
        out("ramp_ms", "")
        return fail("cpu%d frequency %s kHz never reached %d kHz within %d ms of 100%% load" % (args.cpu, last, target, args.timeout_ms))
    out("ramp_ms", "%.3f" % ((hit - t0) / 1e6))
    return 0


def capacities(root, cpus):
    caps = {}
    for cpu in cpus:
        cap = read_int("%s/cpu%d/cpu_capacity" % (root, cpu))
        if cap is None:
            return None
        caps[cpu] = cap
    return caps


def cmd_migrate(args):
    cpus = sorted(os.sched_getaffinity(0))
    caps = capacities(args.root, cpus)
    if caps is None:
        return unavailable("cpu_capacity not readable below %s for every usable CPU" % args.root)
    low = min(caps.values())
    high = max(caps.values())
    if low == high:
        return unavailable("all usable CPUs have capacity %d: no up-migration target" % low)
    start_cpu = [c for c in cpus if caps[c] == low][0]
    out("capacity_table", ",".join("%d:%d" % (c, caps[c]) for c in cpus))
    out("start_cpu", start_cpu)
    out("start_capacity", low)
    os.sched_setaffinity(0, {start_cpu})
    time.sleep(args.cooldown_ms / 1000.0)
    on = current_cpu()
    if on != start_cpu:
        return fail("task not on start cpu%d after pinning (on cpu%d)" % (start_cpu, on))
    os.sched_setaffinity(0, set(cpus))
    t0 = time.monotonic_ns()
    limit = t0 + args.timeout_ms * 1000000
    polls = 0
    hit = None
    end = start_cpu
    while True:
        now = time.monotonic_ns()
        if now > limit:
            break
        end = current_cpu()
        polls += 1
        if end in caps and caps[end] > low:
            hit = now
            break
    out("polls", polls)
    out("end_cpu", end)
    out("end_capacity", caps.get(end, ""))
    if hit is None:
        out("migrate_ms", "")
        return fail("task stayed on capacity-%d cpu%d for %d ms of 100%% load (no up-migration)" % (low, end, args.timeout_ms))
    out("migrate_ms", "%.3f" % ((hit - t0) / 1e6))
    return 0


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--root", default=ROOT)
    sub = parser.add_subparsers(dest="cmd")
    ramp = sub.add_parser("ramp")
    ramp.add_argument("--cpu", type=int, required=True)
    ramp.add_argument("--fraction", type=float, default=0.9)
    ramp.add_argument("--timeout-ms", type=int, default=3000)
    ramp.add_argument("--cooldown-ms", type=int, default=1500)
    mig = sub.add_parser("migrate")
    mig.add_argument("--timeout-ms", type=int, default=3000)
    mig.add_argument("--cooldown-ms", type=int, default=600)
    args = parser.parse_args()
    if args.cmd is None:
        parser.print_usage(sys.stderr)
        return 1
    try:
        if args.cmd == "ramp":
            return cmd_ramp(args)
        return cmd_migrate(args)
    except OSError as err:
        return fail("%s: %s" % (args.cmd, err))


if __name__ == "__main__":
    sys.exit(main())
