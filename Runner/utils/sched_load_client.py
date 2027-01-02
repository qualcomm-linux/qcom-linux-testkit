#!/usr/bin/env python3
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
"""CPU workloads that drive the scheduler and report what the kernel did.

  phase   one task runs light (--run-us busy every --period-us) pinned to
          --start-cpus, is then allowed on --cpus, runs busy for --heavy-ms
          and light again for --light-ms. On every activation (every
          --sample-ms while busy) it records its CPU and its PELT signals
          from /proc/self/sched (se.avg.util_avg, se.avg.util_est,
          se.avg.runnable_avg). The share of each phase the task ran
          (se.sum_exec_runtime) shows how much other tasks on its CPU
          took; for the first --light-window-ms of the light phase the
          /proc/stat busy share of --cpus is reported next to it.
  spread  --tasks busy tasks are pinned to --start-cpu, then allowed on
          --cpus. Records where each task runs, the time to reach distinct
          CPUs, the longest wait for one more distinct CPU before that, each
          task's se.nr_migrations, and its CPU share in the measured window:
          the second half of --duration-ms, or the --duration-ms / 2 after a
          later spread (opened by 1.5 x --duration-ms at the latest).
  uclamp-abi  a child task makes boundary and invalid uclamp requests to
          itself through sched_setattr() and reads each result back with
          sched_getattr() and /proc/self/sched; this process then sets the
          child's clamps by pid. One "ABI case= errno= errname= expect=
          before= after= want= eff=" line per case (want=- for a request
          that must fail; eff= the effective clamps, -1/-1 without
          CONFIG_SCHED_DEBUG), or "ABI-UNSUPPORTED errno=" when the kernel
          refuses utilization clamps.
  uclamp  one task pinned to --cpu runs the --phases list, each with a
          uclamp request made through sched_setattr(). The task reads the
          policy's scaling_cur_freq itself at the end of every light run
          window (every --sample-ms while heavy), with its own util_avg and
          util_est (every --pelt-every light window), so each sample is
          taken while its clamp is part of the rq aggregation. Each phase
          follows --gap-ms of idle time. This
          process, pinned to --sampler-cpu with uclamp.max 0 so it cannot
          raise a policy it shares, tracks scaling_max_freq, the frequency
          changes and the policy CPUs' busy shares. It never writes the
          policy limits. For the --trace-phases indices it sets --trace-on
          to 1 just before the clamp change and back to 0 --trace-ms later
          (at the end of the phase for the --trace-full-phases indices), and
          prints the window as "TRACE phase=N start_ns= applied_ns= end_ns="
          (applied_ns: the clamp change was acknowledged). For the
          --snapshot-phases indices it copies --snapshot-from (a
          /sys/kernel/debug/sched/debug) to <--snapshot-prefix>.p<N>.txt
          --trace-ms after the clamp change and prints "SNAPSHOT phase=N
          t_ms= file=" (file=- when unreadable). For the
          --cgroup-stat-phases indices it prints, per cgroup v2 group with
          a cpu.max quota and per group of the task's cgroup chain,
          "CGSTAT phase=N group= cpu_max= chain= nr_throttled=
          throttled_usec=" with the cpu.stat deltas over the phase.

Common options: --comm sets the task name (prctl PR_SET_NAME) so a tracefs
filter can select the tasks; --trace-on names a tracing_on file that is set
to 1 once the measured part starts and to 0 when it ends.

Every command prints "<TAG> key=value ..." lines on stdout and exits 0 when
it measured, 2 when it could not run (an error line names the errno).
Verdicts are taken by the caller. /proc/stat busy shares are in percent of
one CPU, times in ms from the start of the phase on CLOCK_MONOTONIC.
"""

import argparse
import ctypes
import errno
import os
import select
import signal
import sys
import time

LIBC = ctypes.CDLL(None, use_errno=True)
PR_SET_NAME = 15
SCHED_FLAG_KEEP_POLICY = 0x08
SCHED_FLAG_KEEP_PARAMS = 0x10
SCHED_FLAG_UTIL_CLAMP_MIN = 0x20
SCHED_FLAG_UTIL_CLAMP_MAX = 0x40
UCLAMP_RESET = 0xFFFFFFFF  # (u32)-1 asks the kernel for the default clamp
# sched_setattr / sched_getattr syscall numbers per architecture
SYSCALLS = {
    "aarch64": (274, 275),
    "arm64": (274, 275),
    "x86_64": (314, 315),
    "armv7l": (380, 381),
    "armv8l": (380, 381),
}


class SchedAttr(ctypes.Structure):
    # struct sched_attr, SCHED_ATTR_SIZE_VER1 (include/uapi/linux/sched/types.h)
    _fields_ = [
        ("size", ctypes.c_uint32),
        ("sched_policy", ctypes.c_uint32),
        ("sched_flags", ctypes.c_uint64),
        ("sched_nice", ctypes.c_int32),
        ("sched_priority", ctypes.c_uint32),
        ("sched_runtime", ctypes.c_uint64),
        ("sched_deadline", ctypes.c_uint64),
        ("sched_period", ctypes.c_uint64),
        ("sched_util_min", ctypes.c_uint32),
        ("sched_util_max", ctypes.c_uint32),
    ]


def die(code, message):
    sys.stderr.write("sched_load_client: %s\n" % message)
    sys.stdout.flush()
    sys.exit(code)


def emit(tag, **kv):
    parts = [tag] + ["%s=%s" % (k, v) for k, v in kv.items()]
    sys.stdout.write(" ".join(parts) + "\n")


def now_ns():
    return time.clock_gettime_ns(time.CLOCK_MONOTONIC)


def parse_cpulist(text):
    cpus = set()
    for part in (text or "").split(","):
        part = part.strip()
        if not part:
            continue
        if "-" in part:
            lo, hi = part.split("-", 1)
            cpus.update(range(int(lo), int(hi) + 1))
        else:
            cpus.add(int(part))
    return sorted(cpus)


def cpulist(cpus):
    return ",".join(str(c) for c in sorted(cpus)) or "-"


def parse_caps(text):
    caps = {}
    for part in (text or "").split(","):
        if ":" in part:
            cpu, cap = part.split(":", 1)
            caps[int(cpu)] = int(cap)
    return caps


def set_comm(name):
    if name:
        LIBC.prctl(PR_SET_NAME, ctypes.c_char_p(name.encode()[:15]), 0, 0, 0)


def write_text(path, text):
    if not path:
        return True
    try:
        with open(path, "w") as handle:
            handle.write(text)
        return True
    except OSError as err:
        sys.stderr.write("sched_load_client: write %s to %s: %s\n"
                         % (text.strip(), path, os.strerror(err.errno)))
        return False


def read_text(path):
    try:
        with open(path) as handle:
            return handle.read()
    except OSError:
        return ""


def getcpu():
    cpu = LIBC.sched_getcpu()
    if cpu >= 0:
        return cpu
    return stat_cpu("self")


def stat_fields(pid):
    data = read_text("/proc/%s/stat" % pid)
    if not data or ")" not in data:
        return None
    return data[data.rindex(")") + 2:].split()


def stat_cpu(pid):
    fields = stat_fields(pid)
    # field 39 (processor) is index 36 after "pid (comm)"
    if not fields or len(fields) < 37:
        return -1
    return int(fields[36])


def stat_state(pid):
    fields = stat_fields(pid)
    return fields[0] if fields else ""


def sched_fields(pid, keys):
    out = {}
    for line in read_text("/proc/%s/sched" % pid).splitlines():
        if ":" not in line:
            continue
        key, value = line.rsplit(":", 1)
        key = key.strip()
        if key in keys:
            try:
                out[key] = int(value.strip().split(".")[0])
            except ValueError:
                pass
    return out


# se.avg.util_est is one value since v6.9; older kernels print its EWMA as
# se.avg.util_est.ewma.
UTIL_KEYS = ("se.avg.util_avg", "se.avg.util_est", "se.avg.util_est.ewma",
             "se.avg.runnable_avg", "se.nr_migrations")


def pelt(pid="self"):
    f = sched_fields(pid, UTIL_KEYS)
    return (f.get("se.avg.util_avg", -1),
            f.get("se.avg.util_est", f.get("se.avg.util_est.ewma", -1)),
            f.get("se.nr_migrations", -1))


def pelt_sample(pid="self"):
    """util_avg, util_est and runnable_avg of a task, -1 when not shown."""
    f = sched_fields(pid, UTIL_KEYS)
    return (f.get("se.avg.util_avg", -1),
            f.get("se.avg.util_est", f.get("se.avg.util_est.ewma", -1)),
            f.get("se.avg.runnable_avg", -1))


def task_cgroup(pid):
    """The cgroup v2 path of a task ("0::" line of /proc/<pid>/cgroup), or "-"."""
    for line in read_text("/proc/%s/cgroup" % pid).splitlines():
        if line.startswith("0::"):
            return line[3:].strip() or "/"
    return "-"


def cgroup_uclamp_chain(path, root="/sys/fs/cgroup"):
    """"<dir>:<cpu.uclamp.min>/<cpu.uclamp.max>" for a cgroup and its parents up
    to (not including) the root, joined by commas; "-" when no level has the
    files (no CONFIG_UCLAMP_TASK_GROUP or cgroup v1)."""
    if not path.startswith("/"):
        return "-"
    out = []
    cur = path.rstrip("/")
    while cur:
        lo = read_text(root + cur + "/cpu.uclamp.min").strip()
        hi = read_text(root + cur + "/cpu.uclamp.max").strip()
        if lo or hi:
            out.append("%s:%s/%s" % (cur, lo or "-", hi or "-"))
        cur = cur.rsplit("/", 1)[0]
    return ",".join(out) or "-"


CGROUP_ROOT = "/sys/fs/cgroup"


def cgroup_bandwidth_groups(root=CGROUP_ROOT, limit=4000):
    """The cgroup v2 groups (paths below root) whose cpu.max sets a CFS
    bandwidth quota (not "max ..."), None without cgroup v2. Walks at most
    limit directories."""
    if not os.path.isfile(root + "/cgroup.controllers"):
        return None
    out = []
    seen = 0
    for d, _subdirs, files in os.walk(root):
        seen += 1
        if seen > limit:
            break
        if "cpu.max" in files:
            v = read_text(d + "/cpu.max").split()
            if v and v[0] != "max":
                out.append(d[len(root):] or "/")
    return out


def cgroup_chain(path):
    """A cgroup path and its parents, without the root."""
    out = []
    cur = path.rstrip("/") if path.startswith("/") else ""
    while cur:
        out.append(cur)
        cur = cur.rsplit("/", 1)[0]
    return out


def cgroup_throttle(path, root=CGROUP_ROOT):
    """(nr_throttled, throttled_usec) from a group's cpu.stat, None when it
    has no cpu.stat or no throttle counters."""
    f = {}
    for line in read_text(root + path + "/cpu.stat").splitlines():
        kv = line.split()
        if len(kv) == 2 and kv[1].isdigit():
            f[kv[0]] = int(kv[1])
    if "nr_throttled" not in f:
        return None
    return f["nr_throttled"], f.get("throttled_usec", -1)


def cgroup_stat_start(pid):
    """The CFS bandwidth groups and the task's cgroup chain with their
    throttle counters, before a phase."""
    limited = cgroup_bandwidth_groups()
    if limited is None:
        return None
    groups = list(limited)
    for g in cgroup_chain(task_cgroup(pid)):
        if g not in groups:
            groups.append(g)
    return {g: cgroup_throttle(g) for g in groups}


def cgroup_stat_emit(idx, pid, start):
    """One CGSTAT line per group of cgroup_stat_start, plus the groups the
    task moved into during the phase: cpu.max, whether it is in the task's
    chain at the end, and the nr_throttled and throttled_usec deltas ("-"
    when unknown)."""
    if start is None:
        emit("CGSTAT", phase=idx, group="-", unavailable="no-cgroup2")
        return
    chain = cgroup_chain(task_cgroup(pid))
    groups = list(start) + [g for g in chain if g not in start]
    for g in groups:
        st0 = start.get(g)
        st1 = cgroup_throttle(g)
        cmax = read_text(CGROUP_ROOT + g + "/cpu.max").split()
        emit("CGSTAT", phase=idx, group=g.replace(" ", "_"),
             cpu_max=("/".join(cmax) if cmax else "-"), chain=int(g in chain),
             nr_throttled=(st1[0] - st0[0]) if st0 and st1 else "-",
             throttled_usec=(st1[1] - st0[1]) if st0 and st1 and st0[1] >= 0 else "-")


def allowed_cpus(pid):
    for line in read_text("/proc/%s/status" % pid).splitlines():
        if line.startswith("Cpus_allowed_list:"):
            return line.split(":", 1)[1].strip()
    return "-"


def runtime_ns(pid):
    """se.sum_exec_runtime in ns: /proc/<pid>/schedstat (CONFIG_SCHED_INFO),
    else the ms value of /proc/<pid>/sched; -1 when neither is readable."""
    data = read_text("/proc/%s/schedstat" % pid).split()
    if data:
        return int(data[0])
    for line in read_text("/proc/%s/sched" % pid).splitlines():
        if line.startswith("se.sum_exec_runtime") and ":" in line:
            try:
                return int(float(line.rsplit(":", 1)[1]) * 1e6)
            except ValueError:
                break
    return -1


def run_share(r0, r1, t0, t1):
    """Share of the wall time t0..t1 (ns) the task ran, -1 when unknown."""
    if r0 < 0 or r1 < 0 or t1 <= t0:
        return -1.0
    return (r1 - r0) / float(t1 - t0)


def proc_stat():
    snap = {}
    for line in read_text("/proc/stat").splitlines():
        if line.startswith("cpu") and line[3:4].isdigit():
            vals = line.split()
            nums = [int(v) for v in vals[1:]]
            idle = nums[3] + (nums[4] if len(nums) > 4 else 0)
            snap[int(vals[0][3:])] = (sum(nums[:8]) - idle, sum(nums[:8]))
    return snap


def busy_pct(before, after, cpus=None):
    out = {}
    for cpu, (busy1, tot1) in after.items():
        if cpus is not None and cpu not in cpus:
            continue
        if cpu in before and tot1 > before[cpu][1]:
            out[cpu] = 100.0 * (busy1 - before[cpu][0]) / (tot1 - before[cpu][1])
    return out


def busy_line(values):
    return ",".join("%d:%.0f" % (c, v) for c, v in sorted(values.items())) or "-"


def wait_quiet(cpus, limit_pct, window_ms, timeout_ms):
    """Wait for a window in which every CPU of cpus is at most limit busy."""
    start = now_ns()
    while True:
        s0 = proc_stat()
        time.sleep(window_ms / 1000.0)
        pct = busy_pct(s0, proc_stat(), set(cpus))
        worst = max(pct.items(), key=lambda kv: kv[1]) if pct else (-1, 0.0)
        waited = (now_ns() - start) // 1000000
        if worst[1] <= limit_pct:
            return True, waited, pct
        if waited >= timeout_ms:
            return False, waited, pct


def spin_until(deadline_ns):
    x = 0
    while now_ns() < deadline_ns:
        for _ in range(200):
            x += 1
    return x


def median(values):
    vals = sorted(values)
    if not vals:
        return -1
    mid = len(vals) // 2
    return vals[mid] if len(vals) % 2 else (vals[mid - 1] + vals[mid]) / 2.0


def percentile(values, pct):
    vals = sorted(values)
    if not vals:
        return -1
    idx = min(len(vals) - 1, max(0, int(round(pct / 100.0 * (len(vals) - 1)))))
    return vals[idx]


# ---------------------------------------------------------------- phase
def light_phase(duration_ms, run_us, period_us, tag, samples, t0, mark_ms=0, marks=None):
    """Run light; at the first activation from mark_ms on, append
    (proc_stat(), own runtime, time) to marks."""
    end = now_ns() + duration_ms * 1000000
    period = period_us * 1000
    nxt = now_ns()
    while nxt < end:
        start = now_ns()
        if marks is not None and not marks and start - t0 >= mark_ms * 1000000:
            marks.append((proc_stat(), runtime_ns("self"), now_ns()))
        util, est, run = pelt_sample()
        samples.append((tag, (start - t0) / 1e6, getcpu(), util, est, run))
        spin_until(start + run_us * 1000)
        nxt += period
        delay = nxt - now_ns()
        if delay > 0:
            time.sleep(delay / 1e9)
        else:
            nxt = now_ns()


def heavy_phase(duration_ms, sample_ms, samples, t0):
    end = now_ns() + duration_ms * 1000000
    step = sample_ms * 1000000
    nxt = now_ns()
    while True:
        cur = now_ns()
        if cur >= end:
            break
        if cur >= nxt:
            util, est, run = pelt_sample()
            samples.append(("heavy", (cur - t0) / 1e6, getcpu(), util, est, run))
            nxt = cur + step
        spin_until(min(nxt, end))


def cmd_phase(args):
    start_cpus = parse_cpulist(args.start_cpus)
    cpus = parse_cpulist(args.cpus)
    caps = parse_caps(args.caps)
    if not start_cpus or not cpus or not caps:
        die(2, "--start-cpus, --cpus and --caps are required")
    if args.quiet_max > 0:
        ok, waited, pct = wait_quiet(cpus, args.quiet_max, 500, args.quiet_timeout_ms)
        emit("QUIET", ok=int(ok), waited_ms=waited, busy=busy_line(pct))
    set_comm(args.comm)
    try:
        os.sched_setaffinity(0, start_cpus)
    except OSError as err:
        die(2, "sched_setaffinity(%s): %s" % (cpulist(start_cpus), os.strerror(err.errno)))
    samples = []
    r_warm = runtime_ns("self")
    t_warm = now_ns()
    light_phase(args.warm_ms, args.run_us, args.period_us, "warm", samples, t_warm)
    r_warm_end = runtime_ns("self")
    t_warm_end = now_ns()
    warm_cpu = getcpu()
    try:
        os.sched_setaffinity(0, cpus)
    except OSError as err:
        die(2, "sched_setaffinity(%s): %s" % (cpulist(cpus), os.strerror(err.errno)))
    allowed = sorted(os.sched_getaffinity(0))
    _, _, mig0 = pelt()
    write_text(args.trace_on, "1\n")
    s0 = proc_stat()
    r_heavy = runtime_ns("self")
    t_heavy = now_ns()
    heavy_phase(args.heavy_ms, args.sample_ms, samples, t_heavy)
    s1 = proc_stat()
    r_light = runtime_ns("self")
    t_light = now_ns()
    win_ms = min(args.light_window_ms, args.light_ms)
    marks = []
    light_phase(args.light_ms, args.run_us, args.period_us, "light", samples, t_light,
                win_ms, marks)
    r_end = runtime_ns("self")
    t_end = now_ns()
    s2 = proc_stat()
    if not marks:
        marks.append((s2, r_end, t_end))
    s_win, r_win, t_win = marks[0]
    win_busy = busy_pct(s1, s_win, set(cpus))
    write_text(args.trace_on, "0\n")
    _, _, mig1 = pelt()

    for tag, t_ms, cpu, util, est, run in samples:
        if tag != "warm":
            emit("SAMPLE", phase=tag, t_ms="%.1f" % t_ms, cpu=cpu, util=util, est=est, run=run)
    busy_heavy = busy_pct(s0, s1, set(cpus))
    busy_light = busy_pct(s1, s2, set(cpus))
    emit("BUSY", phase="heavy", cpus=busy_line(busy_heavy))
    emit("BUSY", phase="light", cpus=busy_line(busy_light))

    cap_of = lambda c: caps.get(c, -1)
    start_cap = cap_of(warm_cpu)
    max_cap = max(caps[c] for c in cpus if c in caps)
    min_cap = min(caps[c] for c in cpus if c in caps)
    heavy = [s for s in samples if s[0] == "heavy"]
    light = [s for s in samples if s[0] == "light"]
    warm = [s for s in samples if s[0] == "warm"]
    # Busy time of each CPU in the heavy phase that was not this task's own:
    # the share of heavy samples taken on a CPU approximates the task's time there.
    own = {}
    for s in heavy:
        own[s[2]] = own.get(s[2], 0) + 100.0 / len(heavy)
    foreign = dict((c, v - own.get(c, 0.0)) for c, v in busy_heavy.items())
    bigger_free = [c for c in cpus if cap_of(c) > start_cap and foreign.get(c, 100.0) <= args.busy_max]
    light_busiest = max(busy_light.items(), key=lambda kv: kv[1]) if busy_light else (-1, -1.0)
    up_ms, up_cpu, up_util = -1, -1, -1
    prev_util = warm[-1][3] if warm else -1
    for _, t_ms, cpu, util, _, _ in heavy:
        if cap_of(cpu) > start_cap:
            up_ms, up_cpu, up_util = t_ms, cpu, prev_util
            break
        prev_util = util
    half = heavy[len(heavy) // 2:]
    tail = heavy[-10:]
    heavy_tail_max = (sum(1 for s in half if cap_of(s[2]) == max_cap) / float(len(half))) if half else -1
    # Downmigration: the first light activation on a CPU of lower capacity
    # than the one the busy phase ended on.
    end_cap = cap_of(heavy[-1][2]) if heavy else -1
    down_ms, down_cpu, down_util, down_est, down_min_ms = -1, -1, -1, -1, -1
    for _, t_ms, cpu, util, est, _ in light:
        if down_ms < 0 and cap_of(cpu) < end_cap:
            down_ms, down_cpu, down_util, down_est = t_ms, cpu, util, est
        if down_min_ms < 0 and cap_of(cpu) == min_cap:
            down_min_ms = t_ms
    lhalf = light[len(light) // 2:]
    light_tail_low = (sum(1 for s in lhalf if cap_of(s[2]) < end_cap) / float(len(lhalf))) if lhalf else -1
    emit("PHASE", warm_cpu=warm_cpu, start_cap=start_cap, min_cap=min_cap, max_cap=max_cap,
         allowed=cpulist(allowed), heavy_start_ns=t_heavy, light_start_ns=t_light,
         heavy_samples=len(heavy), light_samples=len(light),
         warm_end_util=(warm[-1][3] if warm else -1),
         up_ms="%.1f" % up_ms, up_cpu=up_cpu, up_cap=cap_of(up_cpu), up_util=up_util,
         heavy_end_cpu=(heavy[-1][2] if heavy else -1), heavy_end_cap=end_cap,
         heavy_end_util=median([s[3] for s in tail]),
         heavy_tail_max_ratio="%.2f" % heavy_tail_max,
         light_first_cpu=(light[0][2] if light else -1),
         down_ms="%.1f" % down_ms, down_cpu=down_cpu, down_cap=cap_of(down_cpu),
         down_util=down_util, down_est=down_est, down_min_ms="%.1f" % down_min_ms,
         light_end_util=median([s[3] for s in light[-10:]]),
         light_end_est=median([s[4] for s in light[-10:]]),
         light_tail_low_ratio="%.2f" % light_tail_low,
         migrations=(mig1 - mig0 if mig0 >= 0 and mig1 >= 0 else -1),
         bigger_free=cpulist(bigger_free), light_busiest="%d:%.0f" % light_busiest,
         heavy_share="%.3f" % run_share(r_heavy, r_light, t_heavy, t_light),
         light_share="%.3f" % run_share(r_light, r_end, t_light, t_end),
         warm_share="%.3f" % run_share(r_warm, r_warm_end, t_warm, t_warm_end),
         light_win_ms="%.0f" % ((t_win - t_light) / 1e6),
         light_win_busy="%.1f" % (max(win_busy.values()) if win_busy else -1),
         light_win_share="%.3f" % run_share(r_light, r_win, t_light, t_win))
    return 0


# ---------------------------------------------------------------- spread
def spread_child(name, start_cpu, wfd, life_s):
    signal.signal(signal.SIGTERM, signal.SIG_DFL)
    set_comm(name)
    signal.alarm(life_s)
    try:
        os.sched_setaffinity(0, [start_cpu])
        os.write(wfd, b"r")
    except OSError:
        os.write(wfd, b"e")
        os._exit(2)
    os.close(wfd)
    x = 0
    while True:
        x += 1


def cmd_spread(args):
    cpus = parse_cpulist(args.cpus)
    if args.start_cpu not in cpus or args.tasks < 1:
        die(2, "--start-cpu must be one of --cpus and --tasks at least 1")
    if args.quiet_max > 0:
        ok, waited, pct = wait_quiet(cpus, args.quiet_max, 500, args.quiet_timeout_ms)
        emit("QUIET", ok=int(ok), waited_ms=waited, busy=busy_line(pct))
    # the round can last up to twice --duration-ms (see the window below)
    life_s = int((args.settle_ms + 2 * args.duration_ms) / 1000) + 30
    rfd, wfd = os.pipe()
    pids = []
    try:
        for _ in range(args.tasks):
            pid = os.fork()
            if pid == 0:
                os.close(rfd)
                spread_child(args.comm, args.start_cpu, wfd, life_s)
            pids.append(pid)
        os.close(wfd)
        got = b""
        deadline = time.monotonic() + 10
        while len(got) < args.tasks and time.monotonic() < deadline:
            ready, _, _ = select.select([rfd], [], [], 0.5)
            if ready:
                chunk = os.read(rfd, 64)
                if not chunk:
                    break
                got += chunk
        if got.count(b"r") != args.tasks:
            die(2, "only %d of %d tasks could be pinned to cpu%d" % (got.count(b"r"), args.tasks, args.start_cpu))
        time.sleep(args.settle_ms / 1000.0)
        stacked = [stat_cpu(p) for p in pids]
        base_mig = [pelt(p)[2] for p in pids]
        write_text(args.trace_on, "1\n")
        t0 = now_ns()
        for pid in pids:
            os.sched_setaffinity(pid, cpus)
        target = min(args.tasks, len(cpus))
        spread_ms = -1
        # progress: the longest time without a new highest distinct-CPU
        # count while below the target (until the end when never reached)
        best, best_ms, stall_ms, stall_from, stall_level = 0, 0.0, 0.0, 0.0, 0
        steady = []
        sample_lines = []
        # The steady and share window is the second half of --duration-ms,
        # or, for a later spread, the --duration-ms / 2 after the tasks
        # first reached the target; it opens at 1.5 x --duration-ms at the
        # latest. So a slow spread is judged by its progress, and the
        # placement after it is still measured over a full window.
        half_ms = args.duration_ms / 2.0
        open_by_ns = t0 + int(args.duration_ms * 1.5e6)
        end_ns = None
        r_mid, s_mid, t_mid = None, None, None
        while True:
            cur = now_ns()
            if r_mid is None and cur >= t0 + half_ms * 1e6 and (spread_ms >= 0 or cur >= open_by_ns):
                r_mid, s_mid, t_mid = [runtime_ns(p) for p in pids], proc_stat(), cur
                end_ns = cur + int(half_ms * 1e6)
            if end_ns is not None and cur >= end_ns:
                break
            where = [stat_cpu(p) for p in pids]
            distinct = len(set(where))
            t_ms = (cur - t0) / 1e6
            sample_lines.append((t_ms, where, distinct))
            if spread_ms < 0:
                if distinct > best:
                    if t_ms - best_ms > stall_ms:
                        stall_ms, stall_from, stall_level = t_ms - best_ms, best_ms, best
                    best, best_ms = distinct, t_ms
                if distinct >= target:
                    spread_ms = t_ms
            if t_mid is not None:
                steady.append(distinct >= target)
            time.sleep(args.sample_ms / 1000.0)
        if spread_ms < 0 and (cur - t0) / 1e6 - best_ms > stall_ms:
            stall_ms, stall_from, stall_level = (cur - t0) / 1e6 - best_ms, best_ms, best
        r_end, s_end, t_end = [runtime_ns(p) for p in pids], proc_stat(), now_ns()
        # a cgroup move or cpuset change by another agent narrows where a
        # task may run, so report both for every task
        end_cg = [task_cgroup(p) for p in pids]
        end_allowed = [allowed_cpus(p) for p in pids]
        for pid in pids:
            os.kill(pid, signal.SIGSTOP)
        stop_deadline = time.monotonic() + 2
        while time.monotonic() < stop_deadline and any(stat_state(p) != "T" for p in pids):
            time.sleep(0.01)
        end_where = [stat_cpu(p) for p in pids]
        end_mig = [pelt(p)[2] for p in pids]
        write_text(args.trace_on, "0\n")
    finally:
        for pid in pids:
            try:
                os.kill(pid, signal.SIGKILL)
            except OSError:
                pass
        for pid in pids:
            try:
                os.waitpid(pid, 0)
            except OSError:
                pass
    left = [p for p in pids if os.path.exists("/proc/%d" % p)]
    for t_ms, where, distinct in sample_lines:
        emit("SAMPLE", t_ms="%.1f" % t_ms, distinct=distinct, cpus=",".join(str(c) for c in where))
    window = (t_end - t_mid) if t_mid else 0
    shares = []
    for idx, pid in enumerate(pids):
        share = ((r_end[idx] - r_mid[idx]) / float(window)) if window > 0 and r_mid[idx] >= 0 else -1
        shares.append(share)
        mig = end_mig[idx] - base_mig[idx] if end_mig[idx] >= 0 and base_mig[idx] >= 0 else -1
        emit("TASK", idx=idx, pid=pid, stacked_cpu=stacked[idx], end_cpu=end_where[idx],
             share="%.3f" % share, migrations=mig, allowed=end_allowed[idx],
             cgroup=end_cg[idx])
    busy = busy_pct(s_mid, s_end, set(cpus)) if s_mid else {}
    own_cpus = sum(s for s in shares if s > 0)
    total_cpus = sum(busy.values()) / 100.0
    migs = [end_mig[i] - base_mig[i] for i in range(len(pids)) if end_mig[i] >= 0 and base_mig[i] >= 0]
    emit("SPREAD", tasks=args.tasks, cpus=cpulist(cpus), target=target,
         start_cpu=args.start_cpu, stacked_ok=int(all(c == args.start_cpu for c in stacked)),
         spread_ms="%.1f" % spread_ms,
         stall_ms="%.1f" % stall_ms, stall_from_ms="%.1f" % stall_from, stall_distinct=stall_level,
         steady_ratio="%.2f" % ((sum(steady) / float(len(steady))) if steady else -1),
         end_distinct=len(set(end_where)),
         min_share="%.3f" % (min(shares) if shares else -1),
         median_share="%.3f" % median(shares),
         window_ms="%.0f" % (window / 1e6),
         migrations=(sum(migs) if len(migs) == len(pids) else -1),
         foreign_cpu="%.2f" % (total_cpus - own_cpus),
         busy=busy_line(busy), leftover=len(left), start_ns=t0, window_ns=t_mid if t_mid else -1)
    return 0


# ---------------------------------------------------------------- uclamp
def sys_numbers():
    nums = SYSCALLS.get(os.uname().machine)
    if not nums:
        die(2, "no sched_setattr syscall number for %s" % os.uname().machine)
    return nums


def setattr_uclamp(umin, umax, pid=0, size=None):
    """Apply a uclamp request to task pid (0: the caller), with struct size
    size (default SCHED_ATTR_SIZE_VER1). Returns errno, 0 on success."""
    attr = SchedAttr()
    attr.size = ctypes.sizeof(SchedAttr) if size is None else size
    attr.sched_flags = SCHED_FLAG_KEEP_POLICY | SCHED_FLAG_KEEP_PARAMS
    if umin is not None:
        attr.sched_flags |= SCHED_FLAG_UTIL_CLAMP_MIN
        attr.sched_util_min = umin
    if umax is not None:
        attr.sched_flags |= SCHED_FLAG_UTIL_CLAMP_MAX
        attr.sched_util_max = umax
    ret = LIBC.syscall(sys_numbers()[0], pid, ctypes.byref(attr), 0)
    return 0 if ret == 0 else ctypes.get_errno()


def force_sched_other():
    """Run the caller as SCHED_OTHER at nice 0's policy (an inherited RT
    policy would make a uclamp.min reset read sched_util_clamp_min_rt_default
    and an RT task raises the frequency on its own). Returns errno, 0 on
    success."""
    try:
        os.sched_setscheduler(0, os.SCHED_OTHER, os.sched_param(0))
    except OSError as err:
        return err.errno
    return 0


def getattr_uclamp(pid=0):
    attr = SchedAttr()
    ret = LIBC.syscall(sys_numbers()[1], pid, ctypes.byref(attr), ctypes.sizeof(SchedAttr), 0)
    if ret != 0:
        return -1, -1
    return attr.sched_util_min, attr.sched_util_max


UCLAMP_KEYS = ("uclamp.min", "uclamp.max", "effective uclamp.min", "effective uclamp.max")


def uclamp_view(pid="self"):
    f = sched_fields(pid, UCLAMP_KEYS + UTIL_KEYS)
    return "req=%s/%s eff=%s/%s util=%s" % (
        f.get("uclamp.min", -1), f.get("uclamp.max", -1),
        f.get("effective uclamp.min", -1), f.get("effective uclamp.max", -1),
        f.get("se.avg.util_avg", -1))


def parse_phase(text):
    """"mode[:min=V][:max=V]" or "mode:reset" -> (mode, min, max)."""
    parts = text.split(":")
    mode, umin, umax = parts[0], None, None
    for part in parts[1:]:
        if part == "reset":
            umin, umax = UCLAMP_RESET, UCLAMP_RESET
        elif part.startswith("min="):
            umin = int(part[4:])
        elif part.startswith("max="):
            umax = int(part[4:])
        elif part != "def":
            raise ValueError(text)
    if mode not in ("light", "heavy"):
        raise ValueError(text)
    return mode, umin, umax


def uclamp_child(cpu, comm, rfd, wfd, run_us, period_us, sample_ms, cur_path, life_s, pelt_every):
    """The clamped task. It reads the policy frequency at the end of each
    light run window and every sample_ms while heavy, so every sample is taken
    while it is runnable and its clamp is in the rq aggregation. Its own
    util_avg and util_est are read with every heavy sample and with every
    pelt_every-th light sample (-1 in the others), so the extra read keeps
    the light load near its run_us/period_us duty cycle."""
    signal.signal(signal.SIGTERM, signal.SIG_DFL)
    set_comm(comm)
    signal.alarm(life_s)
    out = os.fdopen(wfd, "w", buffering=1)
    try:
        os.sched_setaffinity(0, [cpu])
    except OSError as err:
        out.write("error affinity %s\n" % os.strerror(err.errno))
        os._exit(2)
    err = force_sched_other()
    if err:
        out.write("error SCHED_OTHER %s\n" % os.strerror(err))
        os._exit(2)
    out.write("ready\n")
    mode = "idle"
    buf = b""
    period = period_us * 1000
    step = sample_ms * 1000000
    nxt = now_ns()
    t0 = nxt
    samples = []
    windows = 0
    while True:
        if mode == "heavy":
            timeout = 0.0
        elif mode == "light":
            timeout = max(0.0, (nxt - now_ns()) / 1e9)
        else:
            timeout = 1.0
        ready, _, _ = select.select([rfd], [], [], timeout)
        if ready:
            chunk = os.read(rfd, 256)
            if not chunk:
                os._exit(0)
            buf += chunk
            while b"\n" in buf:
                line, buf = buf.split(b"\n", 1)
                words = line.decode().split()
                if words and words[0] == "phase":
                    mode = words[1]
                    umin = None if words[2] == "-" else int(words[2])
                    umax = None if words[3] == "-" else int(words[3])
                    err = 0
                    if umin is not None or umax is not None:
                        err = setattr_uclamp(umin, umax)
                    rb = getattr_uclamp()
                    samples = []
                    windows = 0
                    nxt = now_ns()
                    t0 = nxt
                    out.write("applied %d %d/%d %s\n" % (err, rb[0], rb[1], uclamp_view().replace(" ", ",")))
                elif words and words[0] == "report":
                    mode = "idle"
                    out.write("freqs %s\n" % (",".join("%.0f:%d:%d:%d" % s for s in samples) or "-"))
                elif words and words[0] == "stop":
                    os._exit(0)
            continue
        if mode == "heavy":
            cur = now_ns()
            if cur >= nxt:
                samples.append(((cur - t0) / 1e6, read_khz(cur_path)) + pelt()[:2])
                nxt = cur + step
            spin_until(min(nxt, cur + 1000000))
        elif mode == "light":
            start = now_ns()
            spin_until(start + run_us * 1000)
            stamp = (now_ns() - t0) / 1e6
            khz = read_khz(cur_path)
            own = pelt()[:2] if windows % pelt_every == 0 else (-1, -1)
            windows += 1
            samples.append((stamp, khz) + own)
            nxt += period
            if nxt < now_ns():
                nxt = now_ns()


def snapshot(src, dst):
    """Copy src to dst. Returns dst, or "-" when either is unusable."""
    try:
        with open(src, "rb") as fin, open(dst, "wb") as fout:
            fout.write(fin.read())
    except OSError:
        return "-"
    return dst


# uclamp-abi cases: name, setup request or None, request, expected errno,
# the clamps it must leave (None: unchanged), struct size (None: VER1)
ABI_CASES = (
    ("min_above_scale", None, (1025, None), errno.EINVAL, None, None),
    ("max_above_scale", None, (None, 1025), errno.EINVAL, None, None),
    ("min_above_max", None, (800, 400), errno.EINVAL, None, None),
    ("min_above_current_max", (None, 400), (800, None), errno.EINVAL, None, None),
    ("max_below_current_min", (300, None), (None, 200), errno.EINVAL, None, None),
    ("attr_size_ver0", None, (256, None), errno.EINVAL, None, 48),
    ("full_scale", None, (1024, 1024), 0, (1024, 1024), None),
    ("zero", None, (0, 0), 0, (0, 0), None),
    ("min_equals_max", None, (512, 512), 0, (512, 512), None),
    ("reset_both", (300, 600), (UCLAMP_RESET, UCLAMP_RESET), 0, (0, 1024), None),
    ("reset_min_only", (300, 600), (UCLAMP_RESET, None), 0, (0, 600), None),
)


def eff_view(pid="self"):
    f = sched_fields(pid, UCLAMP_KEYS)
    return "%d/%d" % (f.get("effective uclamp.min", -1), f.get("effective uclamp.max", -1))


def abi_setup(setup):
    """The clamps sched_getattr() reads after a reset and the setup request
    of a case, None without a setup."""
    if setup is None:
        return None
    return (0 if setup[0] is None else setup[0], 1024 if setup[1] is None else setup[1])


def abi_line(case, err, expect, before, after, want, pid="self", setup=None):
    return "ABI case=%s errno=%d errname=%s expect=%s setup=%s before=%d/%d after=%d/%d want=%s eff=%s" % (
        case, err, errno.errorcode.get(err, "OK"), errno.errorcode.get(expect, "OK"),
        "-" if setup is None else "%d/%d" % setup,
        before[0], before[1], after[0], after[1],
        "-" if want is None else "%d/%d" % want, eff_view(pid))


def other_user_pid():
    """pid 1 when this process is not root, lacks CAP_SYS_NICE and pid 1
    belongs to another user, else 0."""
    if os.geteuid() == 0:
        return 0
    caps = 0
    for line in read_text("/proc/self/status").splitlines():
        if line.startswith("CapEff:"):
            try:
                caps = int(line.split()[1], 16)
            except (IndexError, ValueError):
                return 0
    if caps & (1 << 23):  # CAP_SYS_NICE
        return 0
    for line in read_text("/proc/1/status").splitlines():
        if line.startswith("Uid:"):
            fields = line.split()
            if len(fields) > 1 and fields[1].isdigit() and int(fields[1]) != os.geteuid():
                return 1
    return 0


def cmd_uclamp_abi(args):
    to_child_r, to_child_w = os.pipe()
    from_child_r, from_child_w = os.pipe()
    pid = os.fork()
    if pid == 0:
        os.close(to_child_w)
        os.close(from_child_r)
        out = os.fdopen(from_child_w, "w", buffering=1)
        signal.alarm(30)
        # an inherited RT policy resets uclamp.min to
        # sched_util_clamp_min_rt_default, not 0
        perr = force_sched_other()
        out.write("ABI-POLICY policy=%d errno=%d\n" % (os.sched_getscheduler(0), perr))
        err = setattr_uclamp(UCLAMP_RESET, UCLAMP_RESET)
        if err:
            out.write("ABI-UNSUPPORTED errno=%d errname=%s\n" % (err, errno.errorcode.get(err, "?")))
            os._exit(0)
        for case, setup, req, expect, want, size in ABI_CASES:
            setattr_uclamp(UCLAMP_RESET, UCLAMP_RESET)
            if setup is not None:
                setattr_uclamp(*setup)
            before = getattr_uclamp()
            err = setattr_uclamp(req[0], req[1], size=size)
            out.write(abi_line(case, err, expect, before, getattr_uclamp(), want,
                               setup=abi_setup(setup)) + "\n")
        setattr_uclamp(UCLAMP_RESET, UCLAMP_RESET)
        out.write("ready\n")
        os.read(to_child_r, 1)
        os._exit(0)
    os.close(to_child_r)
    os.close(from_child_w)
    reply = os.fdopen(from_child_r)
    rc = 2
    try:
        for line in reply:
            if line.startswith("ready"):
                # the same request by pid from another task
                before = getattr_uclamp(pid)
                err = setattr_uclamp(256, 768, pid=pid)
                sys.stdout.write(abi_line("remote_pid", err, 0, before, getattr_uclamp(pid), (256, 768), pid) + "\n")
                other = other_user_pid()
                if other:
                    # not root, without CAP_SYS_NICE: another user's task
                    # (check_same_owner() in user_check_sched_setscheduler())
                    before = getattr_uclamp(other)
                    err = setattr_uclamp(256, 768, pid=other)
                    sys.stdout.write(abi_line("other_user_pid", err, errno.EPERM, before,
                                              getattr_uclamp(other), None, other) + "\n")
                rc = 0
                break
            sys.stdout.write(line)
            if line.startswith("ABI-UNSUPPORTED"):
                rc = 0
                break
    finally:
        os.close(to_child_w)
        try:
            os.waitpid(pid, 0)
        except OSError:
            pass
    return rc


def read_khz(path):
    text = read_text(path).strip()
    return int(text) if text.isdigit() else -1


def cmd_uclamp(args):
    try:
        phases = [parse_phase(p) for p in args.phases.split()]
        traced = set(int(v) for v in args.trace_phases.split(",") if v)
        full = set(int(v) for v in args.trace_full_phases.split(",") if v)
        snapped = set(int(v) for v in args.snapshot_phases.split(",") if v)
        cgstat = set(int(v) for v in args.cgroup_stat_phases.split(",") if v)
    except ValueError as err:
        die(2, "bad --phases, --trace-phases, --trace-full-phases, --snapshot-phases or --cgroup-stat-phases entry %s" % err)
    if not args.snapshot_from or not args.snapshot_prefix:
        snapped = set()
    if not args.trace_on:
        traced = set()
    pelt_every = max(1, args.pelt_every)
    pol = args.policy_dir
    policy_cpus = set(parse_cpulist(read_text(pol + "/affected_cpus").replace(" ", ",")))
    try:
        os.sched_setaffinity(0, [args.sampler_cpu])
    except OSError as err:
        die(2, "sched_setaffinity(sampler cpu%d): %s" % (args.sampler_cpu, os.strerror(err.errno)))
    orig_max = read_khz(pol + "/scaling_max_freq")
    hw_min = read_khz(pol + "/cpuinfo_min_freq")
    rate_limit = read_text(pol + "/schedutil/rate_limit_us").strip() or \
        read_text(os.path.dirname(pol) + "/schedutil/rate_limit_us").strip() or "-"
    to_child_r, to_child_w = os.pipe()
    from_child_r, from_child_w = os.pipe()
    life_s = int(len(phases) * (args.phase_ms + args.settle_ms + args.gap_ms) / 1000) + 60
    pid = os.fork()
    if pid == 0:
        os.close(to_child_w)
        os.close(from_child_r)
        uclamp_child(args.cpu, args.comm, to_child_r, from_child_w, args.run_us,
                     args.period_us, args.sample_ms, pol + "/scaling_cur_freq", life_s, pelt_every)
    os.close(to_child_r)
    os.close(from_child_w)
    reply = os.fdopen(from_child_r)
    # Clamp this process after the fork (the child would inherit the
    # request): with uclamp.max 0 its own runs cannot raise the frequency of
    # a policy it shares with the clamped task.
    err = setattr_uclamp(0, 0)
    sampler_clamp = "%d/%d" % getattr_uclamp() if err == 0 else errno.errorcode.get(err, str(err))
    emit("UCLAMP-SETUP", pid=pid, sampler_pid=os.getpid(), cpu=args.cpu, sampler_cpu=args.sampler_cpu,
         policy=os.path.basename(pol), policy_cpus=cpulist(policy_cpus),
         orig_max_khz=orig_max, hw_min_khz=hw_min, run_us=args.run_us, period_us=args.period_us,
         gap_ms=args.gap_ms, rate_limit_us=rate_limit, sampler_clamp=sampler_clamp,
         pelt_every=pelt_every, trace_phases=cpulist(traced) or "-")
    rc = 0
    try:
        while True:
            line = reply.readline()
            if not line:
                die(2, "uclamp task exited before it was ready")
            words = line.split()
            if words[0] == "error":
                die(2, "uclamp task: " + " ".join(words[1:]))
            if words[0] == "ready":
                break
        for idx, (mode, umin, umax) in enumerate(phases):
            # The task is idle between phases. The gap lets its PELT signals
            # and the frequency fall under schedutil's own control; the
            # policy limits are never written, because a limit change makes
            # cpufreq set the frequency outside schedutil and forces a
            # schedutil re-evaluation at the phase boundary.
            time.sleep(args.gap_ms / 1000.0)
            cg_start = cgroup_stat_start(pid) if idx in cgstat else None
            start_khz = read_khz(pol + "/scaling_cur_freq")
            # A traced phase records from just before the clamp change, so the
            # trace shows the first frequency requests under the new clamp.
            t_trace = now_ns() if idx in traced and write_text(args.trace_on, "1\n") else None
            os.write(to_child_w, ("phase %s %s %s\n" % (
                mode, "-" if umin is None else umin, "-" if umax is None else umax)).encode())
            ack = reply.readline().split()
            t_ack = now_ns()
            if not ack or ack[0] != "applied":
                die(2, "uclamp task did not acknowledge phase %d: %s" % (idx, " ".join(ack)))
            series = []
            cap = orig_max
            floor = -1
            mins = []
            govs = [read_text(pol + "/scaling_governor").strip() or "-"]
            s0 = None
            t_settle = t_ack + args.settle_ms * 1000000
            t_end = t_settle + args.phase_ms * 1000000
            t_snap = t_ack + args.trace_ms * 1000000 if idx in snapped else None
            last = None
            while True:
                cur = now_ns()
                if cur >= t_end:
                    break
                if t_trace is not None and idx not in full and cur >= t_trace + args.trace_ms * 1000000:
                    write_text(args.trace_on, "0\n")
                    emit("TRACE", phase=idx, start_ns=t_trace, applied_ns=t_ack, end_ns=now_ns())
                    t_trace = None
                if t_snap is not None and cur >= t_snap:
                    emit("SNAPSHOT", phase=idx, t_ms="%.0f" % ((cur - t_ack) / 1e6),
                         file=snapshot(args.snapshot_from, "%s.p%d.txt" % (args.snapshot_prefix, idx)))
                    t_snap = None
                if s0 is None and cur >= t_settle:
                    s0 = proc_stat()
                mx = read_khz(pol + "/scaling_max_freq")
                if mx > 0:
                    cap = min(cap, mx)
                # scaling_min_freq is policy->min, the highest frequency QoS
                # minimum: a raised floor holds the frequency up whatever
                # schedutil requests
                mn = read_khz(pol + "/scaling_min_freq")
                if mn > 0:
                    if not mins or mins[-1][1] != mn:
                        mins.append(((cur - t_ack) / 1e6, mn))
                    if s0 is not None:
                        floor = max(floor, mn)
                khz = read_khz(pol + "/scaling_cur_freq")
                if khz != last:
                    series.append(((cur - t_ack) / 1e6, khz))
                    last = khz
                time.sleep(args.sample_ms / 1000.0)
            if t_trace is not None:
                write_text(args.trace_on, "0\n")
                emit("TRACE", phase=idx, start_ns=t_trace, applied_ns=t_ack, end_ns=now_ns())
            if t_snap is not None:
                emit("SNAPSHOT", phase=idx, t_ms="%.0f" % ((now_ns() - t_ack) / 1e6),
                     file=snapshot(args.snapshot_from, "%s.p%d.txt" % (args.snapshot_prefix, idx)))
            busy = busy_pct(s0, proc_stat(), policy_cpus) if s0 else {}
            if idx in cgstat:
                cgroup_stat_emit(idx, pid, cg_start)
            view = uclamp_view(pid)
            gov_end = read_text(pol + "/scaling_governor").strip() or "-"
            if gov_end != govs[-1]:
                govs.append(gov_end)
            cgroup = task_cgroup(pid)
            os.write(to_child_w, b"report\n")
            rep = reply.readline().split()
            if not rep or rep[0] != "freqs":
                die(2, "uclamp task did not report phase %d: %s" % (idx, " ".join(rep)))
            own = []
            for item in rep[1].split(","):
                vals = item.split(":")
                if len(vals) == 4:
                    own.append((float(vals[0]), int(vals[1]), int(vals[2]), int(vals[3])))
            tail = [o for o in own if o[0] >= args.settle_ms and o[1] > 0]
            judged = [o[1] for o in tail]
            utils = [o[2] for o in tail if o[2] >= 0]
            ests = [o[3] for o in tail if o[3] >= 0]
            others = [v for c, v in busy.items() if c != args.cpu]
            rise = next((t for t, k in series if k >= cap), -1) if cap > 0 else -1
            emit("UCLAMP", phase=idx, mode=mode,
                 req_min=("-" if umin is None else ("reset" if umin == UCLAMP_RESET else umin)),
                 req_max=("-" if umax is None else ("reset" if umax == UCLAMP_RESET else umax)),
                 setattr_errno=ack[1], readback=ack[2], sched=ack[3] if len(ack) > 3 else "-",
                 end_view=view.replace(" ", ","),
                 start_khz=start_khz, cap_khz=cap,
                 samples=len(judged),
                 med_khz=("%.0f" % median(judged)) if judged else -1,
                 p10_khz=percentile(judged, 10) if judged else -1,
                 p90_khz=percentile(judged, 90) if judged else -1,
                 min_khz=min(judged) if judged else -1,
                 max_khz=max(judged) if judged else -1,
                 util_med=("%.0f" % median(utils)) if utils else -1,
                 util_est_med=("%.0f" % median(ests)) if ests else -1,
                 at_cap_ms="%.0f" % rise,
                 load_cpu_busy="%.0f" % busy.get(args.cpu, -1),
                 others_busy_max="%.0f" % (max(others) if others else 0),
                 floor_khz=floor, governor="+".join(govs),
                 cgroup=cgroup, cg_uclamp=cgroup_uclamp_chain(cgroup),
                 min_changes=";".join("%.0f:%d" % m for m in mins[:10]) or "-",
                 changes=";".join("%.0f:%d" % s for s in series[:40]) or "-")
    finally:
        try:
            os.write(to_child_w, b"stop\n")
        except OSError:
            pass
        if traced:
            write_text(args.trace_on, "0\n")
        time.sleep(0.05)
        try:
            os.kill(pid, signal.SIGKILL)
        except OSError:
            pass
        try:
            os.waitpid(pid, 0)
        except OSError:
            pass
    emit("UCLAMP-END", end_max_khz=read_khz(pol + "/scaling_max_freq"), leftover=int(os.path.exists("/proc/%d" % pid)))
    return rc


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="cmd")
    common = argparse.ArgumentParser(add_help=False)
    common.add_argument("--comm", default="")
    common.add_argument("--trace-on", default="")
    common.add_argument("--quiet-max", type=float, default=0.0,
                        help="first wait for a 0.5 s window with every CPU at most this busy (percent)")
    common.add_argument("--quiet-timeout-ms", type=int, default=10000)

    p = sub.add_parser("phase", parents=[common])
    p.add_argument("--start-cpus", required=True)
    p.add_argument("--cpus", required=True)
    p.add_argument("--caps", required=True, help="cpu:capacity,...")
    p.add_argument("--warm-ms", type=int, default=1500)
    p.add_argument("--heavy-ms", type=int, default=3000)
    p.add_argument("--light-ms", type=int, default=3000)
    p.add_argument("--run-us", type=int, default=800)
    p.add_argument("--period-us", type=int, default=16000)
    p.add_argument("--sample-ms", type=int, default=4)
    p.add_argument("--light-window-ms", type=int, default=480,
                   help="report the CPU busy share of the first part of the light phase")
    p.add_argument("--busy-max", type=float, default=50.0,
                   help="a bigger CPU counts as free when its busy share from other tasks is at most this")

    p = sub.add_parser("spread", parents=[common])
    p.add_argument("--tasks", type=int, required=True)
    p.add_argument("--start-cpu", type=int, required=True)
    p.add_argument("--cpus", required=True)
    p.add_argument("--settle-ms", type=int, default=300)
    p.add_argument("--duration-ms", type=int, default=4000)
    p.add_argument("--sample-ms", type=int, default=50)

    sub.add_parser("uclamp-abi", parents=[common])

    p = sub.add_parser("uclamp", parents=[common])
    p.add_argument("--cpu", type=int, required=True)
    p.add_argument("--sampler-cpu", type=int, required=True)
    p.add_argument("--policy-dir", required=True)
    p.add_argument("--phases", required=True)
    p.add_argument("--phase-ms", type=int, default=1500)
    p.add_argument("--settle-ms", type=int, default=200)
    p.add_argument("--gap-ms", type=int, default=400,
                   help="idle time of the task before each phase")
    p.add_argument("--sample-ms", type=int, default=10)
    p.add_argument("--run-us", type=int, default=8000)
    p.add_argument("--period-us", type=int, default=32000)
    p.add_argument("--pelt-every", type=int, default=4,
                   help="read the task's PELT signals every Nth light window")
    p.add_argument("--trace-phases", default="",
                   help="comma separated phase indices recorded through --trace-on")
    p.add_argument("--trace-ms", type=int, default=500,
                   help="time a traced phase records from its clamp change")
    p.add_argument("--trace-full-phases", default="",
                   help="traced phase indices recorded to the end of the phase instead of --trace-ms")
    p.add_argument("--snapshot-from", default="",
                   help="file copied in the --snapshot-phases (sched/debug)")
    p.add_argument("--snapshot-phases", default="",
                   help="comma separated phase indices that copy --snapshot-from --trace-ms after the clamp change")
    p.add_argument("--cgroup-stat-phases", default="",
                   help="comma separated phase indices that report the CFS bandwidth throttling (cpu.stat) of the cgroups with a cpu.max quota and of the task's cgroup chain (CGSTAT lines)")
    p.add_argument("--snapshot-prefix", default="",
                   help="copies are written to <prefix>.p<N>.txt")

    args = parser.parse_args()
    # The launcher looks up a crash backtrace by this PID; flushed now so
    # the line survives a death by signal.
    emit("CLIENT", pid=os.getpid(), cmd=args.cmd)
    sys.stdout.flush()
    # A TERM (bounded timeout) unwinds through the finally blocks, which
    # reap the tasks.
    signal.signal(signal.SIGTERM, lambda signum, frame: sys.exit(3))
    if args.cmd == "phase":
        return cmd_phase(args)
    if args.cmd == "spread":
        return cmd_spread(args)
    if args.cmd == "uclamp":
        return cmd_uclamp(args)
    if args.cmd == "uclamp-abi":
        return cmd_uclamp_abi(args)
    parser.print_help()
    return 2


if __name__ == "__main__":
    sys.exit(main())
