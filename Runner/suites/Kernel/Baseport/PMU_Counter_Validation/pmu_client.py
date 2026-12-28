#!/usr/bin/env python3
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
# Minimal perf_event_open client for the Arm PMU. Prints one line per case:
#   CASE <name> <PASS|FAIL|SKIP> <detail>
import ctypes
import errno
import fcntl
import glob
import os
import struct
import sys
import time

SYS_PERF_EVENT_OPEN = 241  # aarch64
IOC_ENABLE, IOC_DISABLE, IOC_RESET = 0x2400, 0x2401, 0x2403
libc = ctypes.CDLL(None, use_errno=True)
MIN_COUNT = int(os.environ.get("MIN_COUNT", "100000"))
LOOPS = int(os.environ.get("LOOPS", "2000000"))
SLAB_LIMIT_KB = int(os.environ.get("SLAB_LIMIT_KB", "4096"))
CYCLES, INSTR = 0x11, 0x08  # Arm architected CPU_CYCLES, INST_RETIRED


def attr(ptype, config, disabled=True, excl_kernel=False):
    flags = (1 if disabled else 0) | (0x20 if excl_kernel else 0)
    raw = struct.pack("<IIQQQQQ", ptype, 128, config, 0, 0, 3, flags)
    return ctypes.create_string_buffer(raw.ljust(128, b"\0"), 128)


def openev(ptype, config, pid=0, cpu=-1, **kw):
    a = attr(ptype, config, **kw)
    fd = libc.syscall(SYS_PERF_EVENT_OPEN, a, pid, cpu, -1, 0)
    if fd < 0:
        return -1, ctypes.get_errno()
    return fd, 0


def read3(fd):
    data = os.read(fd, 24)
    return struct.unpack("<QQQ", data)


def burn():
    # Keep x to 32 bits: an unbounded Python int grows by about 0.17 bits
    # per pass, so each pass costs more than the last and LOOPS=2000000 took
    # 5e10 cycles (23 s on a Cortex-A55, 98 s on a Cortex-A53).
    x = 0
    for i in range(LOOPS):
        x = (x + (i ^ (x >> 3))) & 0xFFFFFFFF
    return x


def kburn(n=20000):
    # syscall-heavy loop: cycles/instructions retired at EL1
    for _ in range(n):
        os.getppid()
        os.stat("/")


def case(name, ok, detail, skip=False):
    st = "SKIP" if skip else ("PASS" if ok else "FAIL")
    print("CASE %s %s %s" % (name, st, detail))
    sys.stdout.flush()


def nfds():
    return len(os.listdir("/proc/self/fd"))


def memavail():
    for ln in open("/proc/meminfo"):
        if ln.startswith("MemAvailable:"):
            return int(ln.split()[1])
    return 0


def sunreclaim():
    for ln in open("/proc/meminfo"):
        if ln.startswith("SUnreclaim:"):
            return int(ln.split()[1])
    return 0


def stability(ptype, iters):
    # warm-up open/close so lazily created caches are not counted as leaks
    wfd, _ = openev(ptype, CYCLES)
    if wfd >= 0:
        os.close(wfd)
    base_fd, base_mem, base_slab = nfds(), memavail(), sunreclaim()
    bad = []
    completed = 0
    slab_series = []
    # TIME_BUDGET (seconds, 0 = none): do not start an iteration that could
    # end past the budget, so the verdict is published before the caller's
    # timeout with the count that ran (same rule as time_budget_fits).
    budget = int(os.environ.get("TIME_BUDGET", "0"))
    t_start = time.monotonic()
    longest = 0.0
    print("BUDGET time_budget_s=%d iterations=%d loops=%d" % (budget, iters, LOOPS))
    if iters < 1:
        bad.append("ITERATIONS must be >= 1")
    for i in range(iters):
        used = time.monotonic() - t_start
        if budget > 0 and used + longest >= budget:
            bad.append("time budget: stopped before iteration %d of %d, %.0f s of TIME_BUDGET=%d s used and the longest iteration took %.1f s; raise --time-budget or lower --iterations or --loops"
                       % (i, iters, used, budget, longest))
            break
        t_iter = time.monotonic()
        fd, e = openev(ptype, CYCLES)
        if fd < 0:
            bad.append("iter%d open errno=%d" % (i, e))
            break
        fcntl.ioctl(fd, IOC_RESET, 0)
        fcntl.ioctl(fd, IOC_ENABLE, 0)
        burn()
        fcntl.ioctl(fd, IOC_DISABLE, 0)
        c, en, run = read3(fd)
        os.close(fd)
        if c < MIN_COUNT or en != run:
            bad.append("iter%d count=%d en=%d run=%d" % (i, c, en, run))
            break
        completed += 1
        slab_series.append(sunreclaim())
        iter_s = time.monotonic() - t_iter
        longest = max(longest, iter_s)
        print("ITER %d count=%d fds=%d SUnreclaim_kB=%d iter_s=%.2f" % (i, c, nfds(), slab_series[-1], iter_s))
    fd_delta = nfds() - base_fd
    after = []
    for _ in range(3):
        after.append(memavail())
        time.sleep(0.3)
    mem_delta = base_mem - sorted(after)[1]
    # Trend of SUnreclaim over the run: median of the last third against the
    # median of the first third, so a one-off step does not decide the verdict.
    third = max(1, len(slab_series) // 3)
    if slab_series:
        head = sorted(slab_series[:third])[len(slab_series[:third]) // 2]
        tail = sorted(slab_series[-third:])[len(slab_series[-third:]) // 2]
    else:
        head = tail = base_slab
    # Growth against the pre-loop baseline catches early leaks that the head
    # median absorbs; the trend needs enough samples to have distinct thirds.
    total_growth = tail - base_slab
    trend_growth = tail - head if len(slab_series) >= 6 else 0
    slab_delta = max(total_growth, trend_growth)
    print("MEM base_kB=%d after_kB=%s (informational, system-wide, not a gate)" % (base_mem, after))
    print("SLAB base_SUnreclaim_kB=%d first_third_median_kB=%d last_third_median_kB=%d growth_kB=%d (vs_baseline=%d trend=%d, trend gated only with >=6 samples) limit_kB=%d samples=%d" %
          (base_slab, head, tail, slab_delta, total_growth, trend_growth, SLAB_LIMIT_KB, len(slab_series)))
    print("FDS base=%d delta=%d MemAvailable_drop_kB=%d (informational)" % (base_fd, fd_delta, mem_delta))
    case("open_count_close_cycles", not bad and completed == iters,
         "iterations=%d completed=%d elapsed_s=%.0f longest_iter_s=%.1f first_failure=%s"
         % (iters, completed, time.monotonic() - t_start, longest, bad or "none"))
    case("no_fd_leak", fd_delta == 0, "fd delta=%d" % fd_delta)
    case("slab_stable", slab_delta < SLAB_LIMIT_KB,
         "SUnreclaim growth=%d kB (max of last-third median vs baseline and, with >=6 samples, vs first-third median; limit %d, %d iterations)" %
         (slab_delta, SLAB_LIMIT_KB, len(slab_series)))


def kpi(ptype, samples, warmup):
    fd, e = openev(ptype, CYCLES)
    if fd < 0:
        case("kpi_open", False, "errno=%d" % e)
        return
    fcntl.ioctl(fd, IOC_ENABLE, 0)
    import time
    if samples < 1:
        case("read_latency", False, "SAMPLES must be >= 1")
        return
    c0, en0, run0 = read3(fd)
    vals = []
    for i in range(warmup + samples):
        t0 = time.perf_counter_ns()
        for _ in range(1000):
            os.read(fd, 24)
        us = (time.perf_counter_ns() - t0) / 1000.0 / 1000.0
        if i >= warmup:
            vals.append(us)
            print("SAMPLE %d read_us=%.3f" % (i - warmup, us))
    burn()
    c1, en1, run1 = read3(fd)
    os.close(fd)
    print("COUNTER before=%d after=%d time_running before=%d after=%d" % (c0, c1, run0, run1))
    case("counter_advancing", c1 > c0 and run1 > run0,
         "count %d->%d time_running %d->%d" % (c0, c1, run0, run1))
    vals.sort()
    med = vals[len(vals) // 2]
    print("TABLE metric=read_latency unit=us median=%.3f min=%.3f max=%.3f samples=%d" %
          (med, vals[0], vals[-1], len(vals)))
    try:
        os.makedirs("results", exist_ok=True)
        with open("results/PMU_Counter_Read_KPI.csv", "w") as f:
            f.write("sample,read_us\n")
            for k, v in enumerate(vals):
                f.write("%d,%.3f\n" % (k, v))
            f.write("median,%.3f\nmin,%.3f\nmax,%.3f\n" % (med, vals[0], vals[-1]))
    except OSError as ex:
        print("WARN cannot write csv: %s" % ex)
    lim = os.environ.get("MAX_READ_US")
    ok = med > 0 and (not lim or med <= float(lim))
    case("read_latency", ok, "median=%.3fus min=%.3f max=%.3f goal=%s" % (med, vals[0], vals[-1], lim or "none"))
    return med, vals


def parse_cpus(path, online):
    try:
        txt = open(path).read().strip()
    except OSError:
        return set(online)
    out = set()
    for part in txt.split(","):
        if not part:
            continue
        if "-" in part:
            lo, hi = part.split("-", 1)
            out.update(range(int(lo), int(hi) + 1))
        else:
            out.add(int(part))
    return out


def main():
    devs = sorted(glob.glob("/sys/bus/event_source/devices/armv8_*"))
    if not devs:
        case("pmu_device", False, "no armv8_* PMU in event_source", skip=True)
        return
    dev = devs[0]
    ptype = int(open(dev + "/type").read())
    cpumask = open(dev + "/cpus").read().strip() if os.path.exists(dev + "/cpus") else "all"
    print("PMU %s type=%d cpus=%s" % (dev, ptype, cpumask))
    # Per-task events only count while the task runs on a CPU served by this
    # PMU (its "cpus" mask); on partial or heterogeneous PMUs an unpinned task
    # can sit on another CPU and report time_running=0. Pin to the PMU's CPUs.
    all_cpus = set(os.sched_getaffinity(0))
    pmu_cpus = parse_cpus(dev + "/cpus", all_cpus) & all_cpus
    if pmu_cpus and pmu_cpus != all_cpus:
        os.sched_setaffinity(0, pmu_cpus)
    print("AFFINITY pinned=%s all=%s" % (sorted(os.sched_getaffinity(0)), sorted(all_cpus)))
    sys.stdout.flush()
    mode = sys.argv[1] if len(sys.argv) > 1 else "functional"
    if mode == "stability":
        stability(ptype, int(os.environ.get("ITERATIONS", "50")))
        return
    if mode == "kpi":
        kpi(ptype, int(os.environ.get("SAMPLES", "7")), int(os.environ.get("WARMUP", "1")))
        return
    fd, e = openev(ptype, CYCLES)
    if fd < 0:
        try:
            para = open("/proc/sys/kernel/perf_event_paranoid").read().strip()
        except OSError:
            para = "unknown"
        case("open_cycles", False, "perf_event_open on present PMU %s failed errno=%d (%s) uid=%d perf_event_paranoid=%s"
             % (dev, e, os.strerror(e), os.getuid(), para))
        return
    # counting while enabled
    fi, e2 = openev(ptype, INSTR)
    if fi < 0:
        case("open_instructions", False, "errno=%d" % e2)
        return
    for f in (fd, fi):
        fcntl.ioctl(f, IOC_RESET, 0)
        fcntl.ioctl(f, IOC_ENABLE, 0)
    burn()
    for f in (fd, fi):
        fcntl.ioctl(f, IOC_DISABLE, 0)
    cyc, en, run = read3(fd)
    ins, en2, run2 = read3(fi)
    case("count_workload", cyc >= MIN_COUNT and ins >= MIN_COUNT,
         "cycles=%d instructions=%d min=%d" % (cyc, ins, MIN_COUNT))
    case("time_enabled_eq_running", en > 0 and en == run and en2 == run2,
         "cycles en=%d run=%d instr en=%d run=%d" % (en, run, en2, run2))
    ipc = float(ins) / cyc if cyc else 0
    case("ipc_sane", 0.01 < ipc < 16, "ipc=%.3f" % ipc)
    # disabled event does not count
    a = read3(fd)[0]
    burn()
    b = read3(fd)[0]
    case("disabled_not_counting", a == b, "before=%d after=%d" % (a, b))
    # reset
    fcntl.ioctl(fd, IOC_RESET, 0)
    z = read3(fd)[0]
    case("reset_clears", z == 0, "after_reset=%d prior=%d" % (z, b))
    # re-enable resumes
    fcntl.ioctl(fd, IOC_ENABLE, 0)
    burn()
    fcntl.ioctl(fd, IOC_DISABLE, 0)
    r = read3(fd)[0]
    case("reenable_counts", r >= MIN_COUNT, "count=%d" % r)
    # user-only count is not above all-mode count
    fu, e3 = openev(ptype, INSTR, excl_kernel=True)
    if fu >= 0:
        fcntl.ioctl(fi, IOC_RESET, 0)
        fcntl.ioctl(fu, IOC_RESET, 0)
        fcntl.ioctl(fi, IOC_ENABLE, 0)
        fcntl.ioctl(fu, IOC_ENABLE, 0)
        kburn()
        fcntl.ioctl(fi, IOC_DISABLE, 0)
        fcntl.ioctl(fu, IOC_DISABLE, 0)
        all_i, user_i = read3(fi)[0], read3(fu)[0]
        # a kernel-heavy workload must leave a visible EL1 share only counted
        # by the all-mode event; equal counts mean exclude_kernel was ignored
        case("exclude_kernel", 0 < user_i and all_i > user_i + all_i // 20,
             "all=%d user_only=%d kernel_share=%d (need > 5%% of all)" % (all_i, user_i, all_i - user_i))
        os.close(fu)
    else:
        case("exclude_kernel", False, "open errno=%d" % e3)
    for f in (fd, fi):
        os.close(f)
    # negative paths
    for name, args, want in (
            ("bad_type", (0x7fffffff, 0), (errno.ENOENT, errno.EINVAL)),):
        f, e = openev(*args)
        if f >= 0:
            os.close(f)
        case(name, f < 0 and e in want, "fd=%d errno=%d (%s)" % (f, e, os.strerror(e)))
    f, e = openev(ptype, CYCLES, pid=-1, cpu=-1)
    if f >= 0:
        os.close(f)
    case("pid_cpu_both_any", f < 0 and e == errno.EINVAL, "fd=%d errno=%d" % (f, e))
    f, e = openev(ptype, CYCLES, pid=-1, cpu=100000)
    if f >= 0:
        os.close(f)
    case("cpu_out_of_range", f < 0 and e in (errno.EINVAL, errno.ENODEV), "fd=%d errno=%d" % (f, e))
    # per-CPU counting on every online CPU in each PMU's cpus mask
    orig = all_cpus
    bad = []
    rows = []
    ncov = 0
    online = set(orig)
    try:
        for dv in devs:
            dtype = int(open(dv + "/type").read())
            mask = parse_cpus(dv + "/cpus", online)
            for cpu in sorted(online):
                inmask = cpu in mask
                os.sched_setaffinity(0, {cpu})
                f, e = openev(dtype, CYCLES, pid=-1, cpu=cpu, disabled=False)
                tag = "%s/cpu%d" % (os.path.basename(dv), cpu)
                if f < 0:
                    if inmask:
                        bad.append("%s in cpus mask but open errno=%d" % (tag, e))
                    else:
                        rows.append("%s:outside-mask(errno=%d)" % (tag, e))
                    continue
                burn()
                v = read3(f)[0]
                os.close(f)
                rows.append("%s:%d" % (tag, v))
                if inmask:
                    ncov += 1
                    if v < MIN_COUNT:
                        bad.append("%s count=%d" % (tag, v))
    finally:
        os.sched_setaffinity(0, orig)
    print("PERCPU " + " ".join(rows))
    case("per_cpu_cycles", not bad and ncov > 0, "covered=%d bad=%s" % (ncov, bad or "none"))


try:
    main()
except OSError as ex:
    case("client_exception", False, "unexpected OSError errno=%s: %s" % (ex.errno, ex))
    sys.exit(1)
