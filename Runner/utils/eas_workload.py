#!/usr/bin/env python3
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
"""Scheduler placement workload for the Sched_EAS_* suites.

Modes:
  light    800us busy / 16ms sleep task(s), CPU sampled on every activation
  heavy    100% busy task(s), CPU sampled every 2 ms after --ramp. With
           --start-min-ms each task is first pinned to the minimum-capacity
           CPUs for that long, then allowed on every CPU it started with,
           and the ramp and first_big_ms count from that moment
  newtask  light tasks forked one at a time: fork CPU and capacity, time and
           wakeups to the first target CPU, and the target ratio of the
           wakeups after --converge-ms
  widen    light task pinned to the maximum-capacity CPUs for --settle-ms,
           then allowed on every CPU it started with; target ratio of the
           wakeups in --window-ms after the affinity is widened
  idle     only the --idle-wait check, for a caller that starts its own
           clients once the CPUs are idle

The CPU is read with sched_getcpu() and classified with the cpu_capacity map
given in --caps. The target CPUs are the --expect list (the CPUs of the
perf domain the energy model makes cheapest for a light task), or the
minimum-capacity CPUs without it; expect_ratio is the share of samples on
them. For light, newtask and widen the per-CPU busy time from
/proc/stat is checked every BUSY_INTERVAL s against --busy-max. With
--idle-wait every mode first waits for a 0.5 s window with every CPU at or
below --busy-max.
Threads are attributed to the CPU they last ran on: precheck_tasks names the
top ones on the CPUs found busy before the start and busy_tasks those on the
CPUs of the busy intervals, foreign ones (outside this client's session)
first, and precheck_scans and busy_scans give the cost of those scans. For
heavy, foreign_* gives the foreign share of each maximum-capacity CPU
after the ramp, how many of those CPUs stayed at or below --foreign-max (by
default derived from the capacities of the allowed CPUs, 1.0 to never
excuse a heavy miss), and the scan cost.
Light samples are timestamped, and the clean_* keys count only the samples
taken outside the busy intervals (from BUSY_LEAD before to BUSY_LAG after
each one), so a placement miss outside them stays a miss.
Output is key=value lines so a console log can be read without the files.
Exit status: 0 done, 1 worker error, 2 usage, 3 no idle window before start,
4 the allowed CPU set has no maximum-capacity or no target CPU (skip=).
"""
import argparse
import ctypes
import json
import os
import select
import signal
import sys
import time
import traceback

_LIBC = None
LIGHT_RUN = 0.0008
LIGHT_SLEEP = 0.016
BUSY_INTERVAL = 0.1
IDLE_WINDOW = 0.5
# A sample is not clean from BUSY_LEAD before a busy interval to BUSY_LAG
# after it. A CPU whose cpu_util_cfs() does not fit its capacity
# (cpu_overutilized(), fits_capacity() 80% margin) marks the root domain
# overutilized at enqueue or tick (check_update_overutilized_status()), and
# select_task_rq_fair() then skips find_energy_efficient_cpu(). The flag is
# cleared only when load balancing at the root domain finds no overutilized
# group (update_sd_lb_stats()), which on a busy CPU runs once per root
# balance interval (a few hundred ms on a large system), and PELT util
# decays with a 32 ms half-life, hence the lag. From an idle start, util
# needs about 75 ms of continuous running to pass the margin, so a burst
# that began in an interval still at or below --busy-max overutilizes its
# CPU at most about one interval before the busy interval starts, hence the
# lead. rd->overutilized itself is not readable from user space, so this is
# a heuristic: it removes the samples a visible burst can explain, and a
# placement miss outside them stays a miss.
BUSY_LEAD = 0.1
BUSY_LAG = 0.5
# Clean samples needed to judge a ratio (about 0.34 s of light wakeups).
MIN_CLEAN = 20
# Seconds a worker may run beyond its planned run time before it is killed.
CHILD_GRACE = 30.0
STAT = "/proc/stat"
PROC = "/proc"
# Seconds between two scans of the foreign threads (TaskShare). A scan reads
# every /proc/<pid>/task/<tid>/stat, so the light modes scan only while a
# CPU is busy.
TASK_INTERVAL = 0.5
# Foreign threads listed per busy CPU.
TASK_TOP = 3
# A maximum-capacity CPU on which foreign threads ran for more than the
# --foreign-max share of a heavy run is not free for a heavy task: CFS
# shares the CPU with them, and once the task's share fits a smaller CPU
# (foreign_max_for()) misfit and load balancing may legitimately keep it on
# an idle smaller CPU, so its big_ratio does not show the placement. The
# derived default is never below FOREIGN_MIN, the bound for CPUs without a
# smaller capacity to fall back to; 1.0 never excuses a miss.
FOREIGN_MIN = 0.20
POLICIES = {0: "SCHED_OTHER", 1: "SCHED_FIFO", 2: "SCHED_RR",
            3: "SCHED_BATCH", 5: "SCHED_IDLE", 6: "SCHED_DEADLINE"}
# Target CPUs of the expect_ratio keys (--expect), empty for the
# minimum-capacity CPUs.
EXPECT = set()


def cur_cpu():
    """Return the CPU the calling thread runs on, or -1."""
    global _LIBC
    try:
        if _LIBC is None:
            _LIBC = ctypes.CDLL(None, use_errno=True)
        cpu = _LIBC.sched_getcpu()
        if cpu >= 0:
            return cpu
    except (OSError, AttributeError):
        pass
    try:
        with open("/proc/thread-self/stat") as fh:
            data = fh.read()
        return int(data.rsplit(")", 1)[1].split()[36])
    except (OSError, ValueError, IndexError):
        return -1


def parse_cpus(text):
    """Parse a comma separated CPU number list; return a set."""
    cpus = set()
    for item in text.split(","):
        item = item.strip()
        if item:
            cpus.add(int(item))
    return cpus


def targets(caps):
    """Return the target CPU set: EXPECT, or the minimum-capacity CPUs."""
    if EXPECT:
        return set(EXPECT)
    low = min(caps.values())
    return set(c for c in caps if caps[c] == low)


def parse_caps(text):
    caps = {}
    for item in text.split(","):
        if ":" not in item:
            continue
        cpu, cap = item.split(":", 1)
        caps[int(cpu)] = int(cap)
    return caps


def read_cpu_times(path=STAT):
    """Return {cpu: (busy, total)} jiffies from /proc/stat, {} if unreadable."""
    times = {}
    try:
        with open(path) as fh:
            for line in fh:
                if not line.startswith("cpu") or line.startswith("cpu "):
                    continue
                fields = line.split()
                try:
                    vals = [int(v) for v in fields[1:9]]
                    cpu = int(fields[0][3:])
                except ValueError:
                    continue
                vals += [0] * (8 - len(vals))
                total = sum(vals)
                idle = vals[3] + vals[4]
                times[cpu] = (total - idle, total)
    except OSError:
        return {}
    return times


def busy_fracs(before, after):
    """Per-CPU busy fraction between two read_cpu_times() snapshots."""
    out = {}
    for cpu, (busy1, total1) in after.items():
        if cpu not in before:
            continue
        busy0, total0 = before[cpu]
        if total1 > total0:
            out[cpu] = max(0.0, float(busy1 - busy0) / (total1 - total0))
    return out


def worst(fracs):
    if not fracs:
        return -1, 0.0
    cpu = max(fracs, key=lambda c: fracs[c])
    return cpu, fracs[cpu]


def read_tasks(proc=PROC, own_sid=None):
    """Return {tid: (ticks, cpu, comm, policy, own)} of the threads in <proc>.

    ticks is utime + stime, cpu the CPU the thread last ran on (fields 14,
    15 and 39 of /proc/<pid>/task/<tid>/stat), policy field 41, and own is
    True for a thread of session <own_sid> (field 6). The comm is raw bytes
    cut at 15, possibly inside a multi-byte character, so it is decoded as
    ASCII with backslash escapes. {} when <proc> is unreadable."""
    tasks = {}
    try:
        pids = [p for p in os.listdir(proc) if p.isdigit()]
    except OSError:
        return tasks
    for pid in pids:
        tdir = os.path.join(proc, pid, "task")
        try:
            tids = [t for t in os.listdir(tdir) if t.isdigit()]
        except OSError:
            continue
        for tid in tids:
            try:
                with open(os.path.join(tdir, tid, "stat"), "rb") as fh:
                    line = fh.read().decode("ascii", "backslashreplace")
            except (OSError, ValueError):
                continue
            # The comm can hold spaces and ")", so split at the last ")".
            head, _, rest = line.rpartition(")")
            fields = rest.split()
            # fields[0] is field 3 (state), field n is fields[n - 3].
            try:
                tasks[int(tid)] = (int(fields[11]) + int(fields[12]),
                                   int(fields[36]),
                                   "_".join(head.split("(", 1)[-1].split()) or "?",
                                   int(fields[38]),
                                   own_sid is not None and int(fields[3]) == own_sid)
            except (IndexError, ValueError):
                continue
    return tasks


def own_session():
    try:
        return os.getsid(0)
    except OSError:
        return None


def foreign_max_for(caps, allowed=None):
    """Foreign share above which a maximum-capacity CPU is not free.

    A heavy task left (1 - s) of a CPU of capacity top by foreign threads
    has a utilization of about (1 - s) * top. util_fits_cpu() then fits it
    on the next capacity below once (1 - s) * top * 1280 < next * 1024, so
    from that share on misfit balancing may legitimately leave it there.
    top and next are taken from the <allowed> CPUs (all of <caps> when
    None), the only ones the task can run on. Below the share the task does
    not fit next, and misfit balancing moves it back to a top CPU, so no
    upper bound applies. At least FOREIGN_MIN, and FOREIGN_MIN without a
    smaller allowed CPU."""
    use = [caps[c] for c in (caps if allowed is None else allowed)
           if c in caps]
    top = max(use)
    below = [c for c in use if c < top]
    if not below:
        return FOREIGN_MIN
    share = 1.0 - max(below) * 1024.0 / (top * 1280.0)
    return max(FOREIGN_MIN, share)


class TaskShare(object):
    """CPU time of every thread per CPU, accumulated between scans.

    Foreign threads are those outside this client's session: services,
    kernel threads (session 0) and other users' tasks, but not the suite
    shell, a second client it started and their workers. Only they count in
    share(); top() names threads of the own session too, marked
    session=own, so a busy CPU is never reported as empty. The time a
    thread ran between two scans goes to the CPU it last ran on at the
    second scan, so a thread that moved within one interval is counted on
    one CPU, and a thread first seen at a scan counts at most the interval.
    The scan count, threads and scan durations are kept for scan_note()."""

    def __init__(self, proc=PROC):
        self.proc = proc
        self.sid = own_session()
        try:
            self.tick = float(os.sysconf("SC_CLK_TCK"))
        except (AttributeError, ValueError, OSError):
            self.tick = 100.0
        self.last = None
        self.last_t = 0.0
        self.span = 0.0
        self.per = {}
        self.info = {}
        self.available = True
        self.scans = 0
        self.scan_s = []
        self.threads = 0

    def scan(self, now=None):
        t0 = time.monotonic()
        cur = read_tasks(self.proc, self.sid)
        now = time.monotonic() if now is None else now
        self.scans += 1
        self.scan_s.append(time.monotonic() - t0)
        self.threads = max(self.threads, len(cur))
        if not cur:
            self.available = False
        if self.last is not None and now > self.last_t:
            cap = (now - self.last_t) * self.tick
            self.span += now - self.last_t
            for tid, (ticks, cpu, comm, pol, own) in cur.items():
                prev = self.last.get(tid)
                delta = ticks - prev[0] if prev else ticks
                delta = min(float(delta), cap)
                if delta > 0:
                    key = (cpu, tid)
                    self.per[key] = self.per.get(key, 0.0) + delta
                    self.info[tid] = (comm, pol, own)
        self.last, self.last_t = cur, now

    def share(self, cpu):
        """Share of <cpu> the foreign threads used, -1.0 before two scans."""
        if self.span <= 0:
            return -1.0
        used = sum(v for (c, tid), v in self.per.items()
                   if c == cpu and not self.info[tid][2])
        return min(1.0, used / (self.span * self.tick))

    def top(self, cpus, count=TASK_TOP):
        """Describe the busiest threads on each of <cpus>, foreign first.

        Each entry gives the thread's share of that CPU and, as all=, of
        all CPUs together, so a thread that came from another CPU shows."""
        if self.span <= 0:
            return "none sampled"
        total = self.span * self.tick
        alls = {}
        for (_, tid), val in self.per.items():
            alls[tid] = alls.get(tid, 0.0) + val
        out = []
        for cpu in cpus:
            rows = sorted(((not self.info[tid][2], v, tid)
                           for (c, tid), v in self.per.items() if c == cpu),
                          reverse=True)[:count]
            for _, val, tid in rows:
                comm, pol, own = self.info[tid]
                out.append("cpu%d pid=%d comm=%s policy=%s share=%.2f "
                           "all=%.2f%s" % (
                               cpu, tid, comm, POLICIES.get(pol, str(pol)),
                               val / total, alls[tid] / total,
                               " session=own" if own else ""))
        return ", ".join(out) or "none on cpu%s" % ",".join(
            str(c) for c in cpus)

    def scan_note(self):
        """Scan count, threads seen and mean/max scan duration in ms."""
        if not self.scan_s:
            return "scans=0"
        return "scans=%d threads=%d scan_ms_mean=%.1f scan_ms_max=%.1f" % (
            self.scans, self.threads,
            1000.0 * sum(self.scan_s) / len(self.scan_s),
            1000.0 * max(self.scan_s))


def wait_idle(busy_max, wait, stat=STAT, window=IDLE_WINDOW, proc=PROC):
    """Wait up to <wait> s for a window with every CPU <= busy_max busy.

    The threads are scanned just before and after each window, outside its
    /proc/stat interval. Return (idle, worst_cpu, worst_frac,
    seconds_waited, tasks, scans), tasks naming the top threads on the CPUs
    above busy_max and scans the cost of the last window's thread scans
    (TaskShare.scan_note()), both "" when idle."""
    start = time.monotonic()
    while True:
        share = TaskShare(proc)
        share.scan()
        snap0 = read_cpu_times(stat)
        time.sleep(window)
        fracs = busy_fracs(snap0, read_cpu_times(stat))
        share.scan()
        cpu, frac = worst(fracs)
        waited = time.monotonic() - start
        if cpu < 0 or frac <= busy_max:
            return True, cpu, frac, waited, "", ""
        if waited >= wait:
            hot = sorted((c for c in fracs if fracs[c] > busy_max),
                         key=lambda c: -fracs[c])
            return False, cpu, frac, waited, share.top(hot), share.scan_note()


class BusyMonitor(object):
    """Record BUSY_INTERVAL windows in which any CPU was above busy_max.

    While a CPU is busy the threads are scanned every TASK_INTERVAL s (the
    first scan is the baseline), so busy_tasks names what ran on the busy
    CPUs and busy_scans what the scans cost."""

    def __init__(self, busy_max, stat=STAT, interval=BUSY_INTERVAL,
                 proc=PROC):
        self.busy_max = busy_max
        self.stat = stat
        self.tasks = TaskShare(proc)
        self.hot = set()
        self.interval = interval
        self.start = time.monotonic()
        self.last_t = self.start
        self.last = read_cpu_times(stat)
        self.available = bool(self.last)
        self.checked = 0
        self.busy = 0
        self.detail = []
        self.spans = []
        self.finished = False
        self.emitted = False

    def poll(self, force=False):
        if not self.available:
            return
        now = time.monotonic()
        if not force and now - self.last_t < self.interval:
            return
        snap = read_cpu_times(self.stat)
        fracs = busy_fracs(self.last, snap)
        prev_t = self.last_t
        self.last, self.last_t = snap, now
        if not fracs:
            return
        self.checked += 1
        hot = sorted(c for c, f in fracs.items() if f > self.busy_max)
        if hot:
            self.busy += 1
            self.spans.append((prev_t, now))
            self.hot.update(hot)
            if self.tasks.last is None or now - self.tasks.last_t >= TASK_INTERVAL:
                self.tasks.scan(now)
            if len(self.detail) < 5:
                self.detail.append("+%dms:%s" % (
                    (now - self.start) * 1000,
                    "/".join("cpu%d=%.2f" % (c, fracs[c]) for c in hot)))

    def finish(self):
        """Close the last interval once; call before judging samples."""
        if not self.finished:
            self.poll(force=True)
            self.finished = True

    def is_clean(self, when):
        """True when <when> is outside every widened busy interval."""
        for beg, end in self.spans:
            if beg - BUSY_LEAD <= when <= end + BUSY_LAG:
                return False
        return True

    def emit(self):
        if self.emitted:
            return
        self.finish()
        self.emitted = True
        print("busy_max=%.2f" % self.busy_max)
        if not self.available:
            print("busy_monitor=unavailable (%s unreadable)" % self.stat)
            return
        print("busy_checked=%d" % self.checked)
        print("busy_intervals=%d" % self.busy)
        print("busy_detail=%s" % (",".join(self.detail) or "none"))
        if self.busy:
            print("busy_tasks=%s" % self.tasks.top(sorted(self.hot)))
            print("busy_scans=%s" % self.tasks.scan_note())
        print("busy_excluded=%.1fs before to %.1fs after each busy interval"
              % (BUSY_LEAD, BUSY_LAG))


class ForeignMonitor(object):
    """Foreign threads on the maximum-capacity CPUs during a heavy run.

    Scans every TASK_INTERVAL s from <begin> (the end of the ramp) on, with
    the BusyMonitor interface collect() and run_workers() use. A CPU whose
    foreign share is above <limit> is not free for a heavy task."""

    def __init__(self, cpus, begin, limit, source, proc=PROC):
        self.cpus = sorted(cpus)
        self.begin = begin
        self.limit = limit
        self.source = source
        self.tasks = TaskShare(proc)
        self.available = True
        self.finished = False
        self.emitted = False

    def poll(self, force=False):
        now = time.monotonic()
        if now < self.begin:
            return
        if force or self.tasks.last is None or \
                now - self.tasks.last_t >= TASK_INTERVAL:
            self.tasks.scan(now)
            self.available = self.tasks.available

    def finish(self):
        if not self.finished:
            self.poll(force=True)
            self.finished = True

    def emit(self):
        if self.emitted:
            return
        self.finish()
        self.emitted = True
        print("foreign_cpus=%s" % ",".join(str(c) for c in self.cpus))
        print("foreign_scans=%s" % self.tasks.scan_note())
        if not self.available or self.tasks.span <= 0:
            print("foreign_monitor=unavailable (%s task stats unreadable "
                  "or run shorter than one scan)" % self.tasks.proc)
            return
        shares = dict((c, self.tasks.share(c)) for c in self.cpus)
        print("foreign_max=%.2f" % self.limit)
        print("foreign_max_source=%s" % self.source)
        print("foreign_window_s=%.1f" % self.tasks.span)
        print("foreign_share=%s" % ",".join(
            "%d:%.2f" % (c, shares[c]) for c in self.cpus))
        print("foreign_free=%d" % sum(
            1 for c in self.cpus if shares[c] <= self.limit))
        taken = [c for c in self.cpus if shares[c] > self.limit]
        print("foreign_tasks=%s" % (
            self.tasks.top(taken) if taken else "none above %.2f" % self.limit))


def light_activation():
    """Spin for LIGHT_RUN seconds."""
    spin_end = time.perf_counter() + LIGHT_RUN
    while time.perf_counter() < spin_end:
        pass


def pin_min_start(caps, pin_s):
    """Busy-spin pinned to the minimum-capacity CPUs, then widen.

    Return {} on success with the pinned phase evidence, or {"error": ...}."""
    low = min(caps.values())
    allowed = sorted(set(os.sched_getaffinity(0)) & set(caps))
    pinned = [c for c in allowed if caps[c] == low]
    try:
        os.sched_setaffinity(0, pinned)
    except OSError as err:
        return {"error": "pin to %s failed: %s" % (pinned, err)}
    end = time.monotonic() + pin_s
    seen = set()
    while time.monotonic() < end:
        seen.add(cur_cpu())
    before = cur_cpu()
    try:
        os.sched_setaffinity(0, allowed)
    except OSError as err:
        return {"error": "widen to %s failed: %s" % (allowed, err)}
    return {"pinned": pinned, "pinned_seen": sorted(c for c in seen if c >= 0),
            "cpu_before": before}


def run_sampler(mode, duration, ramp, caps, start_min=0.0):
    """Run one task and return its per-CPU sample counts and migrations.

    Light tasks also return the (time, cpu) trace of the counted samples.
    A heavy task with <start_min> > 0 first runs pinned to the
    minimum-capacity CPUs (pin_min_start) and reports first_big_ms, the time
    from the widened affinity to its first sample on a maximum-capacity
    CPU (-1 when none)."""
    pin = {}
    if mode == "heavy" and start_min > 0:
        pin = pin_min_start(caps, start_min)
        if "error" in pin:
            return pin
    top = max(caps.values())
    first_big = -1.0
    start = time.monotonic()
    end = start + duration
    ramp_end = start + ramp
    counts = {}
    trace = []
    last = None
    migrations = 0
    cross = 0
    step = 0.002
    nxt = start
    while True:
        now = time.monotonic()
        if now >= end:
            break
        if mode == "light":
            light_activation()
            sample = True
        else:
            sample = now >= nxt
            if sample:
                nxt = now + step
        if pin and sample and first_big < 0 and caps.get(cur_cpu()) == top:
            first_big = (now - start) * 1000.0
        if sample and now >= ramp_end:
            cpu = cur_cpu()
            if cpu >= 0:
                counts[cpu] = counts.get(cpu, 0) + 1
                if mode == "light":
                    trace.append((now, cpu))
                if last is not None and cpu != last:
                    migrations += 1
                    if caps.get(cpu) != caps.get(last):
                        cross += 1
                last = cpu
        if mode == "light":
            time.sleep(LIGHT_SLEEP)
    res = {"counts": counts, "migrations": migrations, "cross": cross,
           "trace": trace}
    if pin:
        res.update(pin)
        res["first_big_ms"] = first_big
    return res


def light_track(caps, t0, measure_from, end):
    """Run light activations until <end>; sample the CPU on each wakeup.

    Return the counts and the (time, cpu) trace from <measure_from> on, and
    the time and wakeup index of the first activation on a target CPU (-1
    when none)."""
    want = targets(caps)
    counts = {}
    trace = []
    first_ms = -1.0
    first_wakeups = -1
    wakeups = 0
    while True:
        now = time.monotonic()
        if now >= end:
            break
        cpu = cur_cpu()
        if cpu >= 0:
            if first_ms < 0 and cpu in want:
                first_ms = (now - t0) * 1000.0
                first_wakeups = wakeups
            if now >= measure_from:
                counts[cpu] = counts.get(cpu, 0) + 1
                trace.append((now, cpu))
        light_activation()
        time.sleep(LIGHT_SLEEP)
        wakeups += 1
    return {"counts": counts, "trace": trace, "first_ms": first_ms,
            "first_wakeups": first_wakeups, "wakeups": wakeups}


def newtask_child(caps, converge, window):
    """Body of one newly forked light task (spawn() records the fork CPU)."""
    t0 = time.monotonic()
    return light_track(caps, t0, t0 + converge, t0 + converge + window)


def widen_child(caps, settle, window):
    """Pin to the maximum-capacity CPUs, settle, then widen the affinity."""
    top = max(caps.values())
    allowed = sorted(set(os.sched_getaffinity(0)) & set(caps))
    pinned = [c for c in allowed if caps[c] == top]
    if not pinned or not targets(caps) & set(allowed):
        return {"skip": allowed_skip(allowed, caps)}
    try:
        os.sched_setaffinity(0, pinned)
    except OSError as err:
        return {"error": "pin to %s failed: %s" % (pinned, err)}
    t0 = time.monotonic()
    settled = light_track(caps, t0, t0, t0 + settle)
    before = cur_cpu()
    try:
        os.sched_setaffinity(0, allowed)
    except OSError as err:
        return {"error": "widen to %s failed: %s" % (allowed, err)}
    after = cur_cpu()
    t1 = time.monotonic()
    res = light_track(caps, t1, t1, t1 + window)
    res.update({"pinned": pinned, "allowed": allowed,
                "pinned_counts": settled["counts"],
                "cpu_before": before, "cpu_after": after})
    return res


def allowed_skip(allowed, caps):
    """Return why <allowed> cannot show placement by capacity, or ""."""
    top = max(caps.values())
    low = min(caps.values())
    missing = []
    if not [c for c in allowed if caps.get(c) == top]:
        missing.append("maximum-capacity (%d)" % top)
    if EXPECT and not EXPECT & set(allowed):
        missing.append("target (%s)" % ",".join(str(c) for c in sorted(EXPECT)))
    elif not EXPECT and not [c for c in allowed if caps.get(c) == low]:
        missing.append("minimum-capacity (%d)" % low)
    if not missing:
        return ""
    return ("allowed CPU set %s (taskset or cpuset) has no %s CPU of the "
            "online capacity map %s" % (
                ",".join(str(c) for c in allowed) or "none",
                " and no ".join(missing),
                ",".join("%d:%d" % (c, caps[c]) for c in sorted(caps))))


def die_with_parent():
    """Ask the kernel to kill this worker when the client process dies."""
    try:
        libc = ctypes.CDLL(None, use_errno=True)
        libc.prctl(1, int(signal.SIGKILL), 0, 0, 0)  # PR_SET_PDEATHSIG
    except (OSError, AttributeError):
        pass


def spawn(func, *args):
    """Fork a child running func(*args); return (pid, read fd).

    The child's first action is sched_getcpu(), so its result carries the CPU
    wake_up_new_task() chose for it as "fork_cpu"."""
    rfd, wfd = os.pipe()
    pid = os.fork()
    if pid == 0:
        fork_cpu = cur_cpu()
        os.close(rfd)
        status = 0
        try:
            die_with_parent()
            res = func(*args)
            res.setdefault("fork_cpu", fork_cpu)
            with os.fdopen(wfd, "w") as fh:
                json.dump(res, fh)
        except Exception:  # pylint: disable=broad-except
            # The parent then reports "no result"; the traceback says why.
            status = 1
            traceback.print_exc()
            sys.stderr.flush()
        finally:
            os._exit(status)
    os.close(wfd)
    return pid, rfd


def collect(children, monitor, timeout):
    """Wait for (pid, rfd) children while polling the monitor.

    Every child's pipe is drained while it runs, so a result larger than the
    pipe buffer cannot block the child in write(). A child still running
    after <timeout> seconds is killed. Return one dict per child: its
    result, {"error": ...} after a timeout, or None when it sent no valid
    JSON."""
    deadline = time.monotonic() + timeout
    alive = set(pid for pid, _ in children)
    chunks = dict((rfd, []) for _, rfd in children)
    open_fds = set(chunks)
    killed = set()
    while alive or open_fds:
        if monitor is not None:
            monitor.poll()
        if open_fds:
            ready, _, _ = select.select(list(open_fds), [], [], 0.05)
            for rfd in ready:
                data = os.read(rfd, 65536)
                if data:
                    chunks[rfd].append(data)
                else:
                    os.close(rfd)
                    open_fds.discard(rfd)
        else:
            time.sleep(0.05)
        for pid in list(alive):
            done, _ = os.waitpid(pid, os.WNOHANG)
            if done:
                alive.discard(pid)
        if time.monotonic() > deadline and (alive or open_fds):
            for pid, rfd in children:
                if pid in alive:
                    os.kill(pid, signal.SIGKILL)
                    os.waitpid(pid, 0)
                    alive.discard(pid)
                    killed.add(pid)
                if rfd in open_fds:
                    os.close(rfd)
                    open_fds.discard(rfd)
    out = []
    for pid, rfd in children:
        if pid in killed:
            out.append({"error": "timed out after %.0f s and killed" % timeout})
            continue
        try:
            out.append(json.loads(b"".join(chunks[rfd]).decode()))
        except ValueError:
            out.append(None)
    return out


def int_keys(counts):
    return {int(k): v for k, v in counts.items()}


def ratios(counts, caps):
    """Return (samples, little, big, min-capacity, target) ratios."""
    total = sum(counts.values())
    top = max(caps.values())
    low = min(caps.values())
    want = targets(caps)
    big = sum(n for c, n in counts.items() if caps.get(c) == top)
    little = sum(n for c, n in counts.items() if c in caps and caps[c] < top)
    mins = sum(n for c, n in counts.items() if caps.get(c) == low)
    exp = sum(n for c, n in counts.items() if c in want)

    def frac(num):
        return (num / float(total)) if total else 0.0
    return total, frac(little), frac(big), frac(mins), frac(exp)


def fmt_counts(counts):
    return ",".join("%d:%d" % (c, counts[c]) for c in sorted(counts)) or "none"


def summarize(res, caps):
    total, little, big, mins, exp = ratios(res["counts"], caps)
    return {
        "samples": total,
        "little_ratio": little,
        "big_ratio": big,
        "min_ratio": mins,
        "expect_ratio": exp,
        "migrations": res["migrations"],
        "cross_migrations": res["cross"],
        "per_cpu": fmt_counts(res["counts"]),
    }


def kv_lines(prefix, out):
    lines = []
    for key in ("samples", "little_ratio", "big_ratio", "min_ratio",
                "expect_ratio", "migrations", "cross_migrations", "per_cpu"):
        val = out[key]
        if isinstance(val, float):
            val = "%.3f" % val
        lines.append("%s%s=%s" % (prefix, key, val))
    return lines


def clean_counts(trace, monitor):
    """Count the (time, cpu) samples outside the monitor's busy intervals."""
    counts = {}
    for when, cpu in trace:
        if monitor.is_clean(when):
            counts[cpu] = counts.get(cpu, 0) + 1
    return counts


def clean_lines(prefix, counts, caps):
    """Return the clean_* key lines of a clean count map."""
    total, little, big, mins, exp = ratios(counts, caps)
    return ["%sclean_samples=%d" % (prefix, total),
            "%sclean_little_ratio=%.3f" % (prefix, little),
            "%sclean_big_ratio=%.3f" % (prefix, big),
            "%sclean_min_ratio=%.3f" % (prefix, mins),
            "%sclean_expect_ratio=%.3f" % (prefix, exp)]


def judging(monitor):
    """True when busy intervals are known, so clean_* keys can be given."""
    return monitor is not None and monitor.available


def window_moves(trace, caps):
    """Return (migrations, cross-capacity migrations) along a trace."""
    moves = cross = 0
    for (_, prev), (_, cpu) in zip(trace, trace[1:]):
        if cpu != prev:
            moves += 1
            if caps.get(cpu) != caps.get(prev):
                cross += 1
    return moves, cross


def run_workers(args, caps, monitor):
    """Run --workers tasks and print the summary and busy keys first.

    The per-worker keys follow, so a console log cut after its first lines
    still shows the totals."""
    start_min = args.start_min_ms / 1000.0 if args.mode == "heavy" else 0.0
    children = [spawn(run_sampler, args.mode, args.duration, args.ramp, caps,
                      start_min)
                for _ in range(args.workers)]
    results = collect(children, monitor,
                      args.duration + start_min + CHILD_GRACE)
    if monitor is not None:
        monitor.finish()
    merged = {"counts": {}, "migrations": 0, "cross": 0}
    merged_clean = {}
    worker_lines = []
    bad = 0
    for idx, res in enumerate(results):
        if res is None or "counts" not in res:
            worker_lines.append("worker%d_error=%s" % (
                idx, (res or {}).get("error", "no result")))
            bad += 1
            continue
        res["counts"] = int_keys(res["counts"])
        prefix = "worker%d_" % idx
        worker_lines += kv_lines(prefix, summarize(res, caps))
        if "first_big_ms" in res:
            low = min(caps.values())
            stray = [c for c in res["pinned_seen"] if caps.get(c) != low]
            worker_lines += [
                "%spinned_cpus=%s" % (prefix, ",".join(str(c) for c in res["pinned"])),
                "%spinned_seen=%s" % (prefix, ",".join(str(c) for c in res["pinned_seen"]) or "none"),
                "%scpu_before_widen=%d" % (prefix, res["cpu_before"]),
                "%sfirst_big_ms=%.1f" % (prefix, res["first_big_ms"])]
            if stray or not res["pinned_seen"]:
                worker_lines.append("%serror=pinned phase not confined to capacity %d CPUs (seen %s)" % (
                    prefix, low, ",".join(str(c) for c in res["pinned_seen"]) or "none"))
                bad += 1
        if judging(monitor) and args.mode == "light":
            counts = clean_counts(res.get("trace", []), monitor)
            worker_lines += clean_lines(prefix, counts, caps)
            for cpu, num in counts.items():
                merged_clean[cpu] = merged_clean.get(cpu, 0) + num
        for cpu, num in res["counts"].items():
            merged["counts"][cpu] = merged["counts"].get(cpu, 0) + num
        merged["migrations"] += res["migrations"]
        merged["cross"] += res["cross"]
    print("\n".join(kv_lines("", summarize(merged, caps))))
    if judging(monitor) and args.mode == "light":
        print("\n".join(clean_lines("", merged_clean, caps)))
    print("workers=%d" % args.workers)
    if monitor is not None:
        monitor.emit()
    print("\n".join(worker_lines))
    return 1 if bad else 0


def median(vals):
    vals = sorted(vals)
    if not vals:
        return -1.0
    mid = len(vals) // 2
    if len(vals) % 2:
        return float(vals[mid])
    return (vals[mid - 1] + vals[mid]) / 2.0


def report_newtask(results, caps, monitor=None, min_clean=MIN_CLEAN):
    """Print the newtask keys; return 0, or 1 when a task gave no data.

    A fork is placed by sched_balance_find_dst_cpu() (idlest group, no
    energy model), so the fork CPU and the time to the first target CPU are
    reported only. With a busy monitor, clean_worst_expect_ratio is the worst
    target ratio over the tasks with at least <min_clean> clean samples
    (clean_tasks of them)."""
    low = min(caps.values())
    fcaps, firsts, per_task = [], [], []
    forks, fwakes = [], []
    merged = {}
    clean_merged = {}
    clean_worst = []
    clean_total = 0
    moves_total = cross_total = 0
    for idx, res in enumerate(results):
        if res is None or "counts" not in res:
            print("error=task%d %s" % (
                idx, (res or {}).get("error", "sent no result")))
            return 1
        counts = int_keys(res["counts"])
        total, _, _, _, exp = ratios(counts, caps)
        if total == 0:
            print("error=task%d had no wakeups after the convergence window" % idx)
            return 1
        trace = res.get("trace", [])
        moves, cross = window_moves(trace, caps)
        moves_total += moves
        cross_total += cross
        clean = "na"
        if judging(monitor):
            ccounts = clean_counts(trace, monitor)
            ctotal, _, _, _, cexp = ratios(ccounts, caps)
            clean = "%d clean_expect_ratio=%.3f" % (ctotal, cexp)
            if ctotal >= min_clean:
                clean_worst.append(cexp)
                clean_total += ctotal
                for cpu, num in ccounts.items():
                    clean_merged[cpu] = clean_merged.get(cpu, 0) + num
        forks.append(res["fork_cpu"])
        fcaps.append(caps.get(res["fork_cpu"], -1))
        firsts.append(res["first_ms"])
        fwakes.append(res["first_wakeups"])
        per_task.append(exp)
        for cpu, num in counts.items():
            merged[cpu] = merged.get(cpu, 0) + num
        print("task%d fork_cpu=%d fork_capacity=%d first_expect_ms=%.1f "
              "first_expect_wakeups=%d wakeups=%d window_samples=%d "
              "expect_ratio=%.3f window_migrations=%d window_cross=%d "
              "clean_samples=%s per_cpu=%s" % (
                  idx, res["fork_cpu"], fcaps[-1], res["first_ms"],
                  res["first_wakeups"], res["wakeups"], total, exp,
                  moves, cross, clean, fmt_counts(counts)))
    want = targets(caps)
    reached = [f for f in firsts if f >= 0]
    total, little, _, mins, exp = ratios(merged, caps)
    print("tasks=%d" % len(results))
    print("fork_cpus=%s" % ",".join(str(c) for c in forks))
    print("fork_capacities=%s" % ",".join(str(c) for c in fcaps))
    print("fork_min_capacity_ratio=%.3f" % (
        sum(1 for c in fcaps if c == low) / float(len(fcaps))))
    print("fork_expect_ratio=%.3f" % (
        sum(1 for c in forks if c in want) / float(len(forks))))
    print("first_expect_ms=%s" % ",".join("%.1f" % f for f in firsts))
    print("first_expect_wakeups=%s" % ",".join(str(w) for w in fwakes))
    print("reached_expect_tasks=%d" % len(reached))
    print("first_expect_ms_median=%.1f" % median(reached))
    print("first_expect_ms_max=%.1f" % (
        max(reached) if len(reached) == len(firsts) else -1.0))
    print("samples=%d" % total)
    print("expect_ratio=%.3f" % exp)
    print("min_ratio=%.3f" % mins)
    print("little_ratio=%.3f" % little)
    print("worst_expect_ratio=%.3f" % min(per_task))
    print("window_migrations=%d" % moves_total)
    print("window_cross_migrations=%d" % cross_total)
    print("per_cpu=%s" % fmt_counts(merged))
    if judging(monitor):
        print("clean_min_samples=%d" % min_clean)
        print("clean_tasks=%d" % len(clean_worst))
        print("clean_samples=%d" % clean_total)
        _, _, _, _, cexp = ratios(clean_merged, caps)
        print("clean_expect_ratio=%.3f" % cexp)
        if clean_worst:
            print("clean_worst_expect_ratio=%.3f" % min(clean_worst))
    return 0


def report_widen(res, caps, monitor=None):
    """Print the widen keys; return 0, 1 on an invalid run, 4 on skip."""
    if res is None:
        print("error=widen task sent no result")
        return 1
    if "skip" in res:
        print("skip=%s" % res["skip"])
        return 4
    if "error" in res:
        print("error=%s" % res["error"])
        return 1
    top = max(caps.values())
    pinned = int_keys(res["pinned_counts"])
    ptotal = sum(pinned.values())
    pbig = sum(n for c, n in pinned.items() if caps.get(c) == top)
    counts = int_keys(res["counts"])
    total, little, big, mins, exp = ratios(counts, caps)
    moves, cross = window_moves(res.get("trace", []), caps)
    print("pinned_cpus=%s" % ",".join(str(c) for c in res["pinned"]))
    print("widened_cpus=%s" % ",".join(str(c) for c in res["allowed"]))
    print("pinned_samples=%d" % ptotal)
    print("pinned_per_cpu=%s" % fmt_counts(pinned))
    print("cpu_before_widen=%d" % res["cpu_before"])
    print("cpu_after_widen=%d" % res["cpu_after"])
    print("first_expect_ms=%.1f" % res["first_ms"])
    print("first_expect_wakeups=%d" % res["first_wakeups"])
    print("wakeups=%d" % res["wakeups"])
    if ptotal == 0 or pbig != ptotal:
        print("error=pinned phase not confined to capacity %d CPUs "
              "(%d of %d samples)" % (top, pbig, ptotal))
        return 1
    if total == 0:
        print("error=no wakeups after the affinity was widened")
        return 1
    print("samples=%d" % total)
    print("expect_ratio=%.3f" % exp)
    print("min_ratio=%.3f" % mins)
    print("little_ratio=%.3f" % little)
    print("big_ratio=%.3f" % big)
    print("window_migrations=%d" % moves)
    print("window_cross_migrations=%d" % cross)
    print("per_cpu=%s" % fmt_counts(counts))
    if judging(monitor):
        ccounts = clean_counts(res.get("trace", []), monitor)
        print("\n".join(clean_lines("", ccounts, caps)))
    return 0


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--mode", required=True,
                    choices=("light", "heavy", "newtask", "widen", "idle"))
    ap.add_argument("--caps", required=True, help="cpu:capacity,cpu:capacity")
    ap.add_argument("--expect", default="", help="cpu,cpu target CPUs")
    ap.add_argument("--duration", type=float, default=5.0)
    ap.add_argument("--ramp", type=float, default=0.0)
    ap.add_argument("--workers", type=int, default=1)
    ap.add_argument("--tasks", type=int, default=5)
    ap.add_argument("--converge-ms", type=float, default=200.0)
    ap.add_argument("--settle-ms", type=float, default=200.0)
    ap.add_argument("--window-ms", type=float, default=1000.0)
    ap.add_argument("--busy-max", type=float, default=0.80)
    ap.add_argument("--idle-wait", type=float, default=0.0)
    ap.add_argument("--foreign-max", type=float, default=None,
                    help="foreign share above which a big CPU is not free "
                    "for a heavy task, 0 < x <= 1 (1: never), default from "
                    "the capacities of the allowed CPUs")
    ap.add_argument("--min-clean", type=int, default=MIN_CLEAN)
    ap.add_argument("--start-min-ms", type=float, default=0.0)
    ap.add_argument("--stat", default=STAT, help=argparse.SUPPRESS)
    ap.add_argument("--proc", default=PROC, help=argparse.SUPPRESS)
    args = ap.parse_args()
    caps = parse_caps(args.caps)
    if not caps:
        print("error=empty capacity map")
        return 2
    try:
        EXPECT.update(parse_cpus(args.expect))
    except ValueError:
        print("error=invalid --expect %s" % args.expect)
        return 2
    if EXPECT - set(caps):
        print("error=--expect CPUs %s are not in the capacity map" % (
            ",".join(str(c) for c in sorted(EXPECT - set(caps)))))
        return 2
    if args.foreign_max is not None and not 0.0 < args.foreign_max <= 1.0:
        print("error=invalid --foreign-max %s" % args.foreign_max)
        return 2
    if args.mode == "idle" and args.idle_wait <= 0:
        print("error=--mode idle needs --idle-wait")
        return 2
    print("expect_cpus=%s" % ",".join(str(c) for c in sorted(targets(caps))))
    print("expect_source=%s" % ("energy model" if EXPECT else "minimum capacity"))
    if not 0.0 < args.busy_max <= 1.0 or args.tasks < 1 or args.workers < 1 \
            or args.min_clean < 1 or args.start_min_ms < 0:
        print("error=invalid --busy-max, --tasks, --workers, --min-clean or "
              "--start-min-ms")
        return 2
    allowed = sorted(set(os.sched_getaffinity(0)) & set(caps))
    why = allowed_skip(allowed, caps)
    if why:
        print("allowed_cpus=%s" % (",".join(str(c) for c in allowed) or "none"))
        print("skip=%s" % why)
        return 4
    cur_cpu()  # load libc before forking so a child reads its CPU at once
    monitor = None
    if args.idle_wait > 0:
        idle, cpu, frac, waited, tasks, scans = wait_idle(
            args.busy_max, args.idle_wait, args.stat, proc=args.proc)
        print("precheck=%s" % ("idle" if idle else "busy"))
        print("precheck_worst=cpu%d:%.2f" % (cpu, frac))
        print("precheck_wait_s=%.1f" % waited)
        if not idle:
            print("busy_max=%.2f" % args.busy_max)
            print("precheck_tasks=%s" % tasks)
            print("precheck_scans=%s" % scans)
            return 3
    if args.mode == "idle":
        return 0
    # A heavy task keeps its own CPU busy, so instead of the busy time the
    # foreign threads on the maximum-capacity CPUs are measured.
    if args.mode != "heavy":
        monitor = BusyMonitor(args.busy_max, args.stat, proc=args.proc)
    else:
        top = max(caps.values())
        if args.foreign_max is None:
            limit, source = foreign_max_for(caps, allowed), "capacities"
        else:
            limit, source = args.foreign_max, "option"
        monitor = ForeignMonitor(
            [c for c in allowed if caps[c] == top],
            time.monotonic() + args.ramp + args.start_min_ms / 1000.0,
            limit, source, args.proc)
    if args.mode == "newtask":
        conv = args.converge_ms / 1000.0
        win = args.window_ms / 1000.0
        results = []
        for _ in range(args.tasks):
            results += collect([spawn(newtask_child, caps, conv, win)],
                               monitor, conv + win + CHILD_GRACE)
            time.sleep(0.1)
        monitor.finish()
        rc = report_newtask(results, caps, monitor, args.min_clean)
    elif args.mode == "widen":
        settle = args.settle_ms / 1000.0
        win = args.window_ms / 1000.0
        res = collect([spawn(widen_child, caps, settle, win)], monitor,
                      settle + win + CHILD_GRACE)[0]
        monitor.finish()
        rc = report_widen(res, caps, monitor)
    else:
        rc = run_workers(args, caps, monitor)
    if monitor is not None:
        monitor.emit()
    return rc


if __name__ == "__main__":
    sys.exit(main())
