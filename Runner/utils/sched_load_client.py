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
    parser.print_help()
    return 2


if __name__ == "__main__":
    sys.exit(main())
