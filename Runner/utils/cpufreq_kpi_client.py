#!/usr/bin/env python3
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
"""CPUFreq transition and load ramp timing through the cpufreq sysfs ABI.

  transition --policy DIR --method setspeed|minmax --source ATTR
             --targets "KHZ ..." [--table "KHZ ..."] [--warmup N]
             [--timeout-ms N] [--dwell-ms N] [--poll-cpu N] [--budget-s N]
             [--tolerance-khz N]
      Request each target frequency in turn, by writing scaling_setspeed
      (userspace governor) or by pinning scaling_min_freq and
      scaling_max_freq to it (larger limit first when raising), and poll the
      policy attribute ATTR on CLOCK_MONOTONIC until it reports the target
      within --tolerance-khz (default 1 MHz, the tolerance
      cpufreq_verify_current_freq() applies; a caller reading a hardware vote
      quantized to the XO clock passes a wider one). With --table the
      tolerance is kept below half the smallest gap between table
      frequencies, so a neighbouring frequency is never taken for the target.
      One "TRANS" line per request. With --table (the policy's frequencies)
      each line carries span=<table index distance> and class=extreme
      (lowest<->highest), adjacent (neighbours) or other. kpi=0 marks the
      first --warmup requests and requests that do not change the frequency.
      After each request the line records the limits as limit_min= and
      limit_max= (scaling_min_freq, scaling_max_freq), so a caller can see
      a limit that something else moved during the run. A request whose
      target is not reported in time also carries held=1 when the request
      is still in place (scaling_setspeed, or scaling_min_freq, reads the
      target), and cur_after=, scaling_cur_freq read after a short settle
      that lets a resynchronization queued by the polling complete: with
      the limits, this tells a hardware vote held below an applied request
      from a capped or unapplied one. A read error ends the poll and is
      named by read_err=.

  ramp --policy DIR --load-cpu N --source ATTR --table "KHZ ..."
       [--hw-source ATTR] [--iterations N] [--idle-ms N] [--load-ms N]
       [--up-timeout-ms N] [--down-timeout-ms N] [--poll-us N]
       [--poll-cpu N] [--budget-s N] [--heartbeat-ms N]
       [--floor-ms N --floor-restore-khz N] [--cooling "DIR ..."]
      Per iteration: read the cap, the highest --table frequency within
      scaling_max_freq at that moment (a thermal limit lowers it), sample
      ATTR while idle (a cycle whose idle p90 is at the cap is at_top=1 and
      not loaded), start a busy loop pinned to the load CPU, time until
      ATTR reaches the cap (within 1 MHz), keep the load for at least
      --load-ms, then stop it and time until ATTR falls to the p90 of that
      iteration's idle samples. The load evidence covers the load window:
      the load CPU busy share from /proc/stat, and the loop's own CPU time
      from utime+stime in /proc/<pid>/stat as a share of the window. The
      loop refuses to start unless its affinity reads back as the load CPU
      alone, which ends the command with exit 2. One "RAMP" line
      per iteration and "RAMP-SERIES" lines listing each value change.
      With --heartbeat-ms N, a light task pinned to the load CPU wakes
      every N ms during the floor drop, the idle sampling and the
      ramp-down. A governor such as schedutil only re-evaluates a policy on
      scheduler events of its CPUs, so a policy whose CPUs are fully idle
      keeps whatever frequency it last chose, often the cap left by an
      earlier user, and an idle level read there says nothing about the
      governor. With fast switching, schedutil also applies new limits only
      at the next such event. The heartbeat gives the governor those events
      at a negligible load, so the idle level and the return to it are the
      governor's own decisions. It starts before the floor drop, runs for
      100 ms more before the idle sampling and is stopped while the busy
      loop runs, so the load evidence covers the busy loop alone.
      With --floor-ms N, each cycle first lowers scaling_max_freq to the
      lowest --table frequency, waits up to N ms for ATTR to follow, keeps
      the floor for three heartbeat periods (at least 20 ms, "floor_hold_ms"
      in RAMP-INFO) and writes --floor-restore-khz back before the idle
      sampling. The hold lets the governor take the floor as its own
      choice: without fast switching (qcom-cpufreq-hw with an OPP table)
      schedutil's limits callback moves policy->cur to the new limit at
      once, but its own last choice changes only at the next scheduler
      event of the policy's CPUs. Restored before that event, schedutil
      still holds its choice from before the floor, and when it chooses
      that frequency again it skips the request as unchanged, leaving the
      policy at the floor (sugov_update_next_freq()). The caller
      takes that value once from its snapshot: scaling_max_freq reads
      policy->max, which includes every freq QoS cap, so a value read
      during the run could turn a cooling cap into the user limit. A
      frequency left at the cap by an earlier user then no longer decides
      the idle level: the governor chooses it again from the floor.
      "floor_reached" and "floor_ms" record the drop. A cycle in which one
      of the --cooling device directories (the policy's cpufreq cooling
      devices) has cur_state above 0 skips the drop ("floor_skipped=" names
      them). The restore writes only while scaling_max_freq still reads the
      floor: another value was set by another writer and is left, and the
      run stops with "foreign_max=". A restored value held lower by an
      active cooling device is noted as "floor_restore=held_<kHz>_by_<dev>".
      The restore is repeated on any exit; the caller still snapshots and
      restores the limits.
      Each RAMP line gives the busy share of the policy's CPUs other than
      the poll CPU over the idle sampling, from /proc/stat:
      "idle_busy_max=<pct> idle_busy_cpu=<cpu>" for the busiest one and
      "idle_busy=<cpu>:<pct>,..." for all of them, so a cycle at the cap
      while idle can be told from background load.

Records go to stdout, or to the --log file given before the command.
The client only writes the requested controls and times them. The caller
snapshots and restores the policy. Every command prints "<TAG> key=value"
lines on stdout and exits 0 when it ran (verdicts are the caller's), 2 when
it could not run (affinity, unreadable source, failed load start). Errors
name the errno on stderr.
"""

import argparse
import ctypes
import errno
import os
import signal
import sys
import time

TOLERANCE_KHZ = 1000
SERIES_LIMIT = 64
# Settle after a missed target, for a queued policy update to complete.
SETTLE_S = 0.02
# Heartbeat time before the idle sampling, for the governor to act on it.
HEARTBEAT_SETTLE_S = 0.1
# Shortest floor hold, and the hold in heartbeat periods: the governor must
# see a scheduler event of the policy's CPUs while the floor is in place.
FLOOR_HOLD_MIN_S = 0.02
FLOOR_HOLD_BEATS = 3
# The running busy loop and heartbeat, stopped on any exit path.
LOAD = {"pid": None}
HEART = {"pid": None}
# A scaling_max_freq lowered by --floor-ms: the value to write back, the
# floor written and the cooling devices that can hold it lower. Restored on
# any exit path while it still reads the floor.
FLOOR = {"attr": None, "restore": None, "left": None, "cooling": []}
# scaling_max_freq reads policy->max, which the queued policy update sets
# after a write (freq QoS notifier, handle_update()): the time allowed for it.
LIMIT_SETTLE_S = 1.0
# Where the record lines go: stdout, or the --log file.
OUT = {"file": sys.stdout}


def emit(text):
    """Write one record line and flush it, so a killed run keeps it."""
    OUT["file"].write(text + "\n")
    OUT["file"].flush()


def now_ns():
    """CLOCK_MONOTONIC in ns, immune to wall clock steps."""
    return time.monotonic_ns()


def errname(exc):
    """Name of an OSError errno, for the caller's FAIL line."""
    return errno.errorcode.get(exc.errno, str(exc.errno))


def read_khz(path):
    """Read one kHz attribute. None for "<unknown>" or other text."""
    fd = os.open(path, os.O_RDONLY)
    try:
        data = os.read(fd, 64)
    finally:
        os.close(fd)
    text = data.strip()
    return int(text) if text.isdigit() else None


def write_attr(path, value):
    """Write one decimal value, raising OSError with the kernel's errno."""
    fd = os.open(path, os.O_WRONLY)
    try:
        os.write(fd, b"%d\n" % value)
    finally:
        os.close(fd)


def pin_self(cpu):
    """Pin this process to cpu when given. Returns an error text or None."""
    if cpu is None:
        return None
    try:
        os.sched_setaffinity(0, {cpu})
    except OSError as exc:
        return "sched_setaffinity(cpu%d) failed: %s" % (cpu, errname(exc))
    return None


def nearest_rank(values, pct):
    """Nearest-rank percentile of a non-empty list."""
    ordered = sorted(values)
    rank = max(1, -(-len(ordered) * pct // 100))
    return ordered[int(rank) - 1]


def request(policy, method, target):
    """Request target kHz with the selected method."""
    if method == "setspeed":
        write_attr(os.path.join(policy, "scaling_setspeed"), target)
        return
    cur_max = read_khz(os.path.join(policy, "scaling_max_freq"))
    if cur_max is not None and target > cur_max:
        order = ("scaling_max_freq", "scaling_min_freq")
    else:
        order = ("scaling_min_freq", "scaling_max_freq")
    for attr in order:
        write_attr(os.path.join(policy, attr), target)


def request_held(policy, method, target):
    """1 when the request control still reads target, else 0.

    For minmax that is scaling_min_freq: a cap lowers scaling_max_freq
    (and clamps the minimum with it), which the limits record separately.
    """
    attr = "scaling_setspeed" if method == "setspeed" else "scaling_min_freq"
    try:
        value = read_khz(os.path.join(policy, attr))
    except OSError:
        return 0
    return 1 if value == target else 0


def read_or_text(path):
    """A kHz attribute as text: the value, "unknown" or "err_<ERRNO>"."""
    try:
        value = read_khz(path)
    except OSError as exc:
        return "err_" + errname(exc)
    return "unknown" if value is None else str(value)


def cmd_transition(args):
    """Time each requested transition until the source reports it."""
    err = pin_self(args.poll_cpu)
    if err:
        print(err, file=sys.stderr)
        return 2
    source = os.path.join(args.policy, args.source)
    cur_attr = os.path.join(args.policy, "scaling_cur_freq")
    try:
        targets = [int(t) for t in args.targets.split()]
    except ValueError:
        print("--targets must be kHz integers: %r" % args.targets, file=sys.stderr)
        return 2
    try:
        table = sorted(set(int(t) for t in args.table.split()))
    except ValueError:
        print("--table must be kHz integers: %r" % args.table, file=sys.stderr)
        return 2
    try:
        read_khz(source)
    except OSError as exc:
        print("%s unreadable: %s" % (source, errname(exc)), file=sys.stderr)
        return 2
    tolerance = args.tolerance_khz
    gaps = [b - a for a, b in zip(table, table[1:])]
    if gaps and tolerance * 2 > min(gaps):
        tolerance = max(1, min(gaps) // 2)
    emit("TRANS-INFO clock=CLOCK_MONOTONIC method=%s source=%s poll_cpu=%s "
          "timeout_ms=%d dwell_ms=%d targets=%d tolerance_khz=%d"
          % (args.method, args.source,
             "none" if args.poll_cpu is None else args.poll_cpu,
             args.timeout_ms, args.dwell_ms, len(targets), tolerance))
    budget_end = now_ns() + args.budget_s * 1000000000
    timeout_ns = args.timeout_ms * 1000000
    done = 0
    truncated = 0
    for seq, target in enumerate(targets, 1):
        if now_ns() >= budget_end:
            truncated = 1
            break
        try:
            before = read_khz(cur_attr)
        except OSError:
            before = None
        if before is None:
            direction = "unknown"
        elif abs(target - before) < TOLERANCE_KHZ:
            direction = "none"
        else:
            direction = "up" if target > before else "down"
        span = -1
        if before in table and target in table:
            span = abs(table.index(target) - table.index(before))
        if span < 0:
            klass = "unknown"
        elif span == 0:
            klass = "none"
        elif span == len(table) - 1:
            klass = "extreme"
        elif span == 1:
            klass = "adjacent"
        else:
            klass = "other"
        kpi = 1 if seq > args.warmup and direction in ("up", "down") else 0
        meta = "span=%d class=%s kpi=%d" % (span, klass, kpi)
        t0 = now_ns()
        try:
            request(args.policy, args.method, target)
        except OSError as exc:
            emit("TRANS seq=%d from=%s to=%d dir=%s %s write_err=%s"
                  % (seq, before, target, direction, meta, errname(exc)))
            done += 1
            continue
        t1 = now_ns()
        polls = 0
        mismatched = 0
        reached = 0
        value = None
        read_err = ""
        t2 = t1
        while True:
            try:
                value = read_khz(source)
            except OSError as exc:
                read_err = errname(exc)
                value = None
            polls += 1
            t2 = now_ns()
            if value is not None and abs(value - target) < tolerance:
                reached = 1
                break
            mismatched += 1
            if read_err or t2 - t1 >= timeout_ns:
                break
        extra = " read_err=" + read_err if read_err else ""
        if not reached:
            time.sleep(SETTLE_S)
            extra += " held=%d cur_after=%s" % (
                request_held(args.policy, args.method, target),
                read_or_text(cur_attr))
        extra += " limit_min=%s limit_max=%s" % (
            read_or_text(os.path.join(args.policy, "scaling_min_freq")),
            read_or_text(os.path.join(args.policy, "scaling_max_freq")))
        emit("TRANS seq=%d from=%s to=%d dir=%s %s write_us=%.1f reach_us=%.1f "
              "reached=%d polls=%d mismatched=%d last=%s%s"
              % (seq, before, target, direction, meta, (t1 - t0) / 1000.0,
                 (t2 - t0) / 1000.0, reached, polls, mismatched, value, extra))
        done += 1
        if args.dwell_ms:
            time.sleep(args.dwell_ms / 1000.0)
    emit("TRANS-END requested=%d done=%d truncated=%d" % (len(targets), done, truncated))
    return 0


def cpu_times(cpu):
    """(total, idle) jiffies of one CPU from /proc/stat, idle with iowait."""
    tag = "cpu%d" % cpu
    with open("/proc/stat") as stat:
        for line in stat:
            fields = line.split()
            if fields and fields[0] == tag:
                ticks = [int(x) for x in fields[1:]]
                idle = ticks[3] + (ticks[4] if len(ticks) > 4 else 0)
                # guest and guest_nice are already part of user and nice.
                return sum(ticks[:8]), idle
    raise OSError(errno.ENOENT, "%s not in /proc/stat" % tag)


def cpus_times(cpus):
    """{cpu: (total, idle)} jiffies from one /proc/stat read, for the CPUs
    of cpus that it lists (an offline CPU is left out)."""
    want = set("cpu%d" % cpu for cpu in cpus)
    times = {}
    with open("/proc/stat") as stat:
        for line in stat:
            fields = line.split()
            if fields and fields[0] in want:
                ticks = [int(x) for x in fields[1:]]
                idle = ticks[3] + (ticks[4] if len(ticks) > 4 else 0)
                times[int(fields[0][3:])] = (sum(ticks[:8]), idle)
    return times


def busy_text(before, after):
    """(max_pct, cpu, "cpu:pct,...") over the CPUs with ticks in both
    snapshots; (None, None, "none") without any."""
    shares = []
    for cpu in sorted(before):
        if cpu not in after:
            continue
        total = after[cpu][0] - before[cpu][0]
        if total <= 0:
            continue
        shares.append((cpu, 100.0 * (total - (after[cpu][1] - before[cpu][1])) / total))
    if not shares:
        return None, None, "none"
    top = max(shares, key=lambda item: item[1])
    return top[1], top[0], ",".join("%d:%.1f" % item for item in shares)


def cpu_list(text):
    """CPU numbers from a sysfs list such as "0 1 2 3" or "0-3,6"."""
    cpus = []
    for word in text.replace(",", " ").split():
        low, _, high = word.partition("-")
        cpus.extend(range(int(low), int(high or low) + 1))
    return cpus


def task_ticks(pid):
    """utime + stime of a task in clock ticks, fields 14 and 15 of
    /proc/<pid>/stat, or None when unreadable."""
    try:
        with open("/proc/%d/stat" % pid) as stat:
            text = stat.read()
    except OSError:
        return None
    fields = text[text.rfind(")") + 2:].split()
    if len(fields) < 13:
        return None
    return int(fields[11]) + int(fields[12])


def tick_state(cpu):
    """(idle_calls, idle_sleeps, tick_stopped) of cpu from /proc/timer_list,
    or None when it is unreadable (it is root-only) or has no such fields.

    idle_calls counts the idle entries that asked to stop the tick
    (tick_nohz_idle_stop_tick()), idle_sleeps those that stopped it.
    schedutil's single-CPU policy hold, sugov_hold_freq(), keeps the last
    request while idle_calls has not moved, so on such a policy a window with
    a delta of 0 shows the hold rather than the governor's choice.
    """
    try:
        with open("/proc/timer_list") as timers:
            lines = timers.read().splitlines()
    except OSError:
        return None
    current = None
    found = {}
    for line in lines:
        text = line.strip()
        if text.startswith("cpu: "):
            current = text[5:].strip()
            continue
        if text.startswith("Tick Device"):
            current = None
            continue
        if current != str(cpu) or not text.startswith("."):
            continue
        key, _, value = text[1:].partition(":")
        key = key.strip()
        if key in ("idle_calls", "idle_sleeps", "tick_stopped"):
            try:
                found[key] = int(value.strip())
            except ValueError:
                return None
    if len(found) != 3:
        return None
    return found["idle_calls"], found["idle_sleeps"], found["tick_stopped"]


def task_switches(pid):
    """Voluntary plus involuntary context switches of a task from
    /proc/<pid>/status, or None when unreadable."""
    if not pid:
        return None
    total = 0
    seen = 0
    try:
        with open("/proc/%d/status" % pid) as status:
            for line in status:
                if line.startswith(("voluntary_ctxt_switches:", "nonvoluntary_ctxt_switches:")):
                    total += int(line.split(":", 1)[1])
                    seen += 1
    except (OSError, ValueError):
        return None
    return total if seen == 2 else None


def start_load(cpu, seconds, period_s=None):
    """Fork a busy loop pinned to cpu, or with period_s a heartbeat that
    sleeps period_s between wakeups.

    Returns (pid, None) or (None, error). The task confirms its affinity
    reads back as cpu alone before it signals ready.
    """
    rfd, wfd = os.pipe()
    pid = os.fork()
    if pid == 0:
        os.close(rfd)
        try:
            os.sched_setaffinity(0, {cpu})
            allowed = os.sched_getaffinity(0)
        except OSError as exc:
            os.write(wfd, ("e" + errname(exc)).encode())
            os._exit(1)
        if allowed != {cpu}:
            os.write(wfd, ("eaffinity_reads_%s" % ",".join(str(c) for c in sorted(allowed))).encode())
            os._exit(1)
        parent = os.getppid()
        try:
            # PR_SET_PDEATHSIG: the loop dies with the client.
            ctypes.CDLL(None).prctl(1, signal.SIGKILL)
        except (OSError, AttributeError):
            pass
        if os.getppid() != parent:  # The client died before PDEATHSIG was set.
            os._exit(1)
        os.write(wfd, b"r")
        os.close(wfd)
        end = time.monotonic() + seconds
        while time.monotonic() < end:
            if period_s:
                time.sleep(period_s)
                continue
            for _ in range(20000):
                pass
        os._exit(0)
    os.close(wfd)
    msg = os.read(rfd, 64).decode(errors="replace")
    os.close(rfd)
    if msg != "r":
        os.waitpid(pid, 0)
        return None, "load start on cpu%d failed: %s" % (cpu, msg[1:] or "no ready signal")
    return pid, None


def stop_load(pid):
    """Kill and reap the busy loop."""
    try:
        os.kill(pid, signal.SIGKILL)
    except OSError:
        pass
    try:
        os.waitpid(pid, 0)
    except OSError:
        pass


def start_heartbeat(cpu, period_s, seconds):
    """Start the heartbeat task on cpu for at most seconds. Returns True when it runs."""
    pid, err = start_load(cpu, seconds, period_s)
    if err:
        print("heartbeat " + err, file=sys.stderr)
        return False
    HEART["pid"] = pid
    return True


def stop_heartbeat():
    """Stop the heartbeat task when it runs."""
    if HEART["pid"]:
        stop_load(HEART["pid"])
        HEART["pid"] = None


def series_text(series):
    """Compact "ms:kHz" change list, bounded."""
    words = ["%.1f:%d" % (ms, khz) for ms, khz in series[:SERIES_LIMIT]]
    if len(series) > SERIES_LIMIT:
        words.append("+%d_more" % (len(series) - SERIES_LIMIT))
    return " ".join(words) if words else "none"


def cap_of(table, scaling_max):
    """Highest table frequency within scaling_max (scaling_max itself when
    it is below the table or unreadable as a number)."""
    if scaling_max is None:
        return table[-1]
    allowed = [f for f in table if f <= scaling_max + TOLERANCE_KHZ]
    return allowed[-1] if allowed else scaling_max


def cooling_active(dirs):
    """"<cooling_device>:<cur_state>" for each cooling device directory
    whose cur_state reads above 0."""
    active = []
    for path in dirs:
        try:
            with open(os.path.join(path, "cur_state")) as state_file:
                state = state_file.read().strip()
        except OSError:
            continue
        if state.isdigit() and int(state) > 0:
            active.append("%s:%s" % (os.path.basename(path), state))
    return active


def settle_read(path, want, timeout_s):
    """Read a kHz attribute until it reads want or timeout_s passed, and
    return the last value."""
    end = time.monotonic() + timeout_s
    while True:
        value = read_khz(path)
        if value == want or time.monotonic() >= end:
            return value
        time.sleep(0.002)


def floor_restore():
    """Write the restore value back to a scaling_max_freq lowered by
    floor_drop, only while it still reads the floor.

    Returns (state, detail): ("ok", None) when restored or nothing is left
    to restore, ("held", "<kHz>_by_<devices>") when written but an active
    cooling device holds it lower, ("foreign", "<kHz>") when another writer
    set it, which is left in place, ("error", text) otherwise.
    """
    attr = FLOOR["attr"]
    if attr is None:
        return "ok", None
    try:
        now = read_khz(attr)
    except OSError as exc:
        return "error", "floor_restore_read_%s" % errname(exc)
    if now == FLOOR["restore"]:
        FLOOR["attr"] = None
        return "ok", None
    if now != FLOOR["left"]:
        FLOOR["attr"] = None
        return "foreign", str(now)
    try:
        write_attr(attr, FLOOR["restore"])
        back = settle_read(attr, FLOOR["restore"], LIMIT_SETTLE_S)
    except OSError as exc:
        return "error", "floor_restore_%s" % errname(exc)
    FLOOR["attr"] = None
    if back == FLOOR["restore"]:
        return "ok", None
    active = cooling_active(FLOOR["cooling"])
    if back is not None and back < FLOOR["restore"] and active:
        return "held", "%d_by_%s" % (back, ",".join(active))
    return "error", "floor_restore_readback_%s" % back


def floor_drop(max_attr, source, floor_khz, restore_khz, timeout_ms, poll_s, hold_s):
    """Lower scaling_max_freq to floor_khz, wait for source to follow, keep
    the floor for hold_s once reached and write restore_khz back. Returns
    (reached, ms, state, detail), state and detail as floor_restore
    returns them."""
    FLOOR["attr"], FLOOR["restore"], FLOOR["left"] = max_attr, restore_khz, floor_khz
    try:
        write_attr(max_attr, floor_khz)
    except OSError as exc:
        # Nothing was written: there is no limit to restore.
        FLOOR["attr"] = None
        return 0, None, "error", "floor_write_%s" % errname(exc)
    back = settle_read(max_attr, floor_khz, LIMIT_SETTLE_S)
    if back != floor_khz:
        state, detail = floor_restore()
        note = "" if state == "ok" else "_restore_%s_%s" % (state, detail)
        return 0, None, "error", "floor_not_applied_reads_%s%s" % (back, note)
    start = now_ns()
    ms, _, _, _, _ = poll_phase(source, start, timeout_ms * 1000000, poll_s,
                                lambda v: v <= floor_khz + TOLERANCE_KHZ)
    if ms is not None:
        # A limits callback that moved policy->cur itself leaves the
        # governor's own choice unchanged until its next update.
        time.sleep(hold_s)
    state, detail = floor_restore()
    return (0 if ms is None else 1), ms, state, detail


def poll_phase(source, start_ns, limit_ns, poll_s, done):
    """Poll source from start_ns until done(value) or limit_ns elapsed.

    Returns (reached_ms or None, series of changes, max, min, last).
    """
    series = []
    last = None
    vmax = None
    vmin = None
    while True:
        value = read_khz(source)
        t = now_ns()
        if value is not None:
            if value != last:
                series.append(((t - start_ns) / 1e6, value))
                last = value
            vmax = value if vmax is None else max(vmax, value)
            vmin = value if vmin is None else min(vmin, value)
            if done(value):
                return (t - start_ns) / 1e6, series, vmax, vmin, last
        if t - start_ns >= limit_ns:
            return None, series, vmax, vmin, last
        time.sleep(poll_s)


def cmd_ramp(args):
    """Time ramp-up under a pinned load and ramp-down after it stops."""
    err = pin_self(args.poll_cpu)
    if err:
        print(err, file=sys.stderr)
        return 2
    if args.poll_cpu == args.load_cpu:
        print("--poll-cpu must differ from --load-cpu", file=sys.stderr)
        return 2
    heart_s = args.heartbeat_ms / 1000.0
    source = os.path.join(args.policy, args.source)
    hw_source = os.path.join(args.policy, args.hw_source) if args.hw_source else None
    max_attr = os.path.join(args.policy, "scaling_max_freq")
    try:
        table = sorted(set(int(t) for t in args.table.split()))
    except ValueError:
        print("--table must be kHz integers: %r" % args.table, file=sys.stderr)
        return 2
    if not table:
        print("--table is empty", file=sys.stderr)
        return 2
    if args.floor_ms and args.floor_restore_khz is None:
        print("--floor-ms needs --floor-restore-khz, the snapshot value to write back",
              file=sys.stderr)
        return 2
    FLOOR["cooling"] = args.cooling.split()
    hold_s = max(FLOOR_HOLD_MIN_S, FLOOR_HOLD_BEATS * heart_s)
    try:
        read_khz(source)
        read_khz(max_attr)
        cpu_times(args.load_cpu)
        with open(os.path.join(args.policy, "related_cpus")) as related:
            related_text = related.read()
    except OSError as exc:
        print("ramp setup failed: %s %s" % (errname(exc), exc.strerror), file=sys.stderr)
        return 2
    try:
        idle_cpus = [c for c in cpu_list(related_text) if c != args.poll_cpu]
    except ValueError:
        print("ramp setup failed: related_cpus is not a CPU list: %r" % related_text,
              file=sys.stderr)
        return 2
    poll_s = args.poll_us / 1e6
    clk_tck = os.sysconf("SC_CLK_TCK")
    emit("RAMP-INFO clock=CLOCK_MONOTONIC source=%s hw_source=%s load_cpu=%d "
          "poll_cpu=%s table=%d..%d poll_us=%d idle_ms=%d load_ms=%d "
          "up_timeout_ms=%d down_timeout_ms=%d clk_tck=%d heartbeat_ms=%d floor_ms=%d "
          "floor_hold_ms=%d floor_restore_khz=%s cooling_devices=%d idle_busy_cpus=%s"
          % (args.source, args.hw_source or "none", args.load_cpu,
             "none" if args.poll_cpu is None else args.poll_cpu, table[0],
             table[-1], args.poll_us, args.idle_ms, args.load_ms,
             args.up_timeout_ms, args.down_timeout_ms, clk_tck, args.heartbeat_ms,
             args.floor_ms, round(hold_s * 1000), args.floor_restore_khz,
             len(FLOOR["cooling"]), ",".join(str(c) for c in idle_cpus) or "none"))
    budget_end = now_ns() + args.budget_s * 1000000000
    load_s = (max(args.load_ms, args.up_timeout_ms) + 5000) / 1000.0
    def on_term(signum, _frame):
        sys.exit(128 + signum)

    signal.signal(signal.SIGTERM, on_term)
    signal.signal(signal.SIGINT, on_term)
    done = 0
    truncated = 0
    stopped = 0
    for it in range(1, args.iterations + 1):
        if now_ns() >= budget_end:
            truncated = 1
            break
        # The heartbeat runs through the floor drop: with fast switching
        # the governor applies the lowered limit only on a scheduler event
        # of the policy's CPUs.
        if heart_s and not start_heartbeat(args.load_cpu, heart_s, max(1, (budget_end - now_ns()) // 1000000000 + 1)):
            emit("RAMP i=%d error=heartbeat_start" % it)
            return 2
        floor_note = ""
        if args.floor_ms:
            active = cooling_active(FLOOR["cooling"])
            if active:
                # scaling_max_freq carries their cap: no floor drop now.
                floor_note = " floor_skipped=%s" % ",".join(active)
            else:
                reached, ms, state, detail = floor_drop(max_attr, source, table[0],
                                                        args.floor_restore_khz,
                                                        args.floor_ms, poll_s, hold_s)
                if state == "foreign":
                    stop_heartbeat()
                    emit("RAMP i=%d foreign_max=%s floor_khz=%d restore_khz=%d"
                         % (it, detail, table[0], args.floor_restore_khz))
                    stopped = 1
                    break
                if state == "error":
                    emit("RAMP i=%d error=%s" % (it, detail))
                    return 2
                floor_note = " floor_reached=%d floor_ms=%s" % (reached, "none" if ms is None else "%.1f" % ms)
                if state == "held":
                    floor_note += " floor_restore=held_%s" % detail
        if heart_s:
            # Let the governor act on the heartbeat events after the floor
            # drop before the idle level is sampled.
            time.sleep(HEARTBEAT_SETTLE_S)
        scaling_max = read_khz(max_attr)
        up_khz = cap_of(table, scaling_max)
        t_idle = now_ns()
        busy0 = cpus_times(idle_cpus)
        idle = []
        while now_ns() - t_idle < args.idle_ms * 1000000:
            value = read_khz(source)
            if value is not None:
                idle.append(value)
            time.sleep(poll_s)
        busy_max, busy_cpu, busy_all = busy_text(busy0, cpus_times(idle_cpus))
        stop_heartbeat()
        if not idle:
            emit("RAMP i=%d error=no_idle_sample source=%s" % (it, args.source))
            done += 1
            continue
        idle_p50 = nearest_rank(idle, 50)
        idle_p90 = nearest_rank(idle, 90)
        down_khz = idle_p90
        line = ("RAMP i=%d scaling_max=%s idle_n=%d idle_p50=%d idle_p90=%d idle_max=%d "
                "down_khz=%d up_khz=%d idle_busy_max=%s idle_busy_cpu=%s idle_busy=%s%s"
                % (it, scaling_max, len(idle), idle_p50, idle_p90, max(idle), down_khz, up_khz,
                   "none" if busy_max is None else "%.1f" % busy_max,
                   "none" if busy_cpu is None else busy_cpu, busy_all, floor_note))
        # An idle level at the cap leaves no ramp to time either way.
        if idle_p90 + TOLERANCE_KHZ > up_khz:
            emit(line + " at_top=1")
            done += 1
            continue
        pid, err = start_load(args.load_cpu, load_s)
        if err:
            print(err, file=sys.stderr)
            emit(line + " at_top=0 error=load_start")
            return 2
        LOAD["pid"] = pid
        t_start = now_ns()
        s0 = cpu_times(args.load_cpu)
        k0 = task_ticks(pid)
        up_ms, up_series, up_max, _, _ = poll_phase(
            source, t_start, args.up_timeout_ms * 1000000, poll_s,
            lambda v, cap=up_khz: v + TOLERANCE_KHZ > cap)
        # Hold the load for the rest of the window, tracking any drop.
        hold_min = None
        while now_ns() - t_start < args.load_ms * 1000000:
            value = read_khz(source)
            if value is not None:
                up_max = value if up_max is None else max(up_max, value)
                if up_ms is not None:
                    hold_min = value if hold_min is None else min(hold_min, value)
            time.sleep(poll_s)
        # The load CPU is fully busy until the loop stops, so its idle calls
        # do not move between this read and the stop. Reading /proc/timer_list
        # here, inside the load window whose CPU shares are read after it,
        # keeps its cost out of the timed ramp-down.
        tick0 = tick_state(args.load_cpu)
        req_end = read_khz(source)
        hw_khz = "none"
        if hw_source:
            try:
                hw_val = read_khz(hw_source)
                hw_khz = "unknown" if hw_val is None else str(hw_val)
            except OSError as exc:
                hw_khz = "err_" + errname(exc)
        s1 = cpu_times(args.load_cpu)
        k1 = task_ticks(pid)
        t_stop = now_ns()
        stop_load(pid)
        LOAD["pid"] = None
        if heart_s and not start_heartbeat(args.load_cpu, heart_s, max(1, (budget_end - now_ns()) // 1000000000 + 1)):
            emit(line + " at_top=0 error=heartbeat_start")
            return 2
        cap_end = cap_of(table, read_khz(max_attr))
        load_ms = (t_stop - t_start) / 1e6
        d_total = s1[0] - s0[0]
        d_idle = s1[1] - s0[1]
        busy = 100.0 * (d_total - d_idle) / d_total if d_total > 0 else 0.0
        if k0 is None or k1 is None or load_ms <= 0:
            task_pct = "unknown"
        else:
            task_pct = "%.1f" % (100.0 * (k1 - k0) / clk_tck / (load_ms / 1000.0))
        # Down-window evidence: idle entries of the load CPU that asked to
        # stop its tick (the single-CPU schedutil hold keys on them), its
        # busy share, the heartbeat's switches and the hardware frequency at
        # the end. The window starts before the /proc/stat and heartbeat
        # reads, so their small cost counts against the ramp-down.
        t_down = now_ns()
        d0 = cpu_times(args.load_cpu)
        hb0 = task_switches(HEART["pid"])
        down_ms, down_series, _, down_min, down_last = poll_phase(
            source, t_down, args.down_timeout_ms * 1000000, poll_s,
            lambda v, idle_level=down_khz: v <= idle_level)
        tick1 = tick_state(args.load_cpu)
        d1 = cpu_times(args.load_cpu)
        hb1 = task_switches(HEART["pid"])
        down_hw = "none"
        if hw_source:
            try:
                hw_val = read_khz(hw_source)
                down_hw = "unknown" if hw_val is None else str(hw_val)
            except OSError as exc:
                down_hw = "err_" + errname(exc)
        stop_heartbeat()
        if tick0 is None or tick1 is None:
            tick_text = "down_idle_calls_d=unknown down_idle_sleeps_d=unknown down_tick_stopped=unknown"
        else:
            tick_text = "down_idle_calls_d=%d down_idle_sleeps_d=%d down_tick_stopped=%d" % (
                tick1[0] - tick0[0], tick1[1] - tick0[1], tick1[2])
        dd_total = d1[0] - d0[0]
        down_busy = "%.1f" % (100.0 * (dd_total - (d1[1] - d0[1])) / dd_total) if dd_total > 0 else "unknown"
        hb_text = "unknown" if hb0 is None or hb1 is None else str(hb1 - hb0)
        emit(line + (" at_top=0 up_reached=%d up_ms=%s up_max=%s hold_min=%s load_ms=%.1f "
                      "busy_pct=%.1f stat_ticks=%d load_cpu=%d task_pct=%s "
                      "task_ticks=%s req_end=%s hw_khz=%s cap_end=%s down_reached=%d down_ms=%s "
                      "down_min=%s down_last=%s %s down_busy=%s hb_switches=%s down_hw_khz=%s")
              % (0 if up_ms is None else 1,
                 "none" if up_ms is None else "%.1f" % up_ms,
                 up_max, hold_min, load_ms, busy, d_total, args.load_cpu,
                 task_pct, "unknown" if k0 is None or k1 is None else k1 - k0, req_end, hw_khz,
                 cap_end, 0 if down_ms is None else 1,
                 "none" if down_ms is None else "%.1f" % down_ms,
                 down_min, down_last, tick_text, down_busy, hb_text, down_hw))
        emit("RAMP-SERIES i=%d phase=up %s" % (it, series_text(up_series)))
        emit("RAMP-SERIES i=%d phase=down %s" % (it, series_text(down_series)))
        done += 1
    emit("RAMP-END iterations=%d done=%d truncated=%d foreign_stop=%d"
         % (args.iterations, done, truncated, stopped))
    return 0


def positive(text):
    """argparse type: integer >= 1."""
    value = int(text)
    if value < 1:
        raise argparse.ArgumentTypeError("must be >= 1")
    return value


def non_negative(text):
    """argparse type: integer >= 0."""
    value = int(text)
    if value < 0:
        raise argparse.ArgumentTypeError("must be >= 0")
    return value


def main():
    """Parse the command line and run one command."""
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--log", default=None,
                        help="write the record lines to this file instead of stdout")
    sub = parser.add_subparsers(dest="cmd", required=True)
    trans = sub.add_parser("transition")
    trans.add_argument("--policy", required=True)
    trans.add_argument("--method", choices=("setspeed", "minmax"), required=True)
    trans.add_argument("--source", choices=("cpuinfo_cur_freq", "scaling_cur_freq"), required=True)
    trans.add_argument("--targets", required=True)
    trans.add_argument("--table", default="")
    trans.add_argument("--warmup", type=non_negative, default=1)
    trans.add_argument("--timeout-ms", type=positive, default=500)
    trans.add_argument("--dwell-ms", type=non_negative, default=20)
    trans.add_argument("--poll-cpu", type=non_negative, default=None)
    trans.add_argument("--budget-s", type=positive, default=300)
    trans.add_argument("--tolerance-khz", type=positive, default=TOLERANCE_KHZ)
    ramp = sub.add_parser("ramp")
    ramp.add_argument("--policy", required=True)
    ramp.add_argument("--load-cpu", type=non_negative, required=True)
    ramp.add_argument("--source", choices=("cpuinfo_cur_freq", "scaling_cur_freq"), required=True)
    ramp.add_argument("--hw-source", choices=("cpuinfo_cur_freq",), default=None)
    ramp.add_argument("--table", required=True)
    ramp.add_argument("--iterations", type=positive, default=5)
    ramp.add_argument("--idle-ms", type=positive, default=500)
    ramp.add_argument("--load-ms", type=positive, default=2000)
    ramp.add_argument("--up-timeout-ms", type=positive, default=2000)
    ramp.add_argument("--down-timeout-ms", type=positive, default=3000)
    ramp.add_argument("--poll-us", type=positive, default=1000)
    ramp.add_argument("--poll-cpu", type=non_negative, default=None)
    ramp.add_argument("--budget-s", type=positive, default=600)
    ramp.add_argument("--heartbeat-ms", type=non_negative, default=0)
    ramp.add_argument("--floor-ms", type=non_negative, default=0)
    ramp.add_argument("--floor-restore-khz", type=positive, default=None)
    ramp.add_argument("--cooling", default="")
    args = parser.parse_args()
    if args.log:
        try:
            OUT["file"] = open(args.log, "w")
        except OSError as exc:
            print("--log %s: %s" % (args.log, errname(exc)), file=sys.stderr)
            return 2
    if args.cmd == "transition":
        return cmd_transition(args)
    try:
        return cmd_ramp(args)
    except OSError as exc:
        print("ramp aborted: %s %s %s" % (errname(exc), exc.strerror, exc.filename or ""),
              file=sys.stderr)
        return 2
    finally:
        if LOAD["pid"]:
            stop_load(LOAD["pid"])
        stop_heartbeat()
        state, detail = floor_restore()
        if state == "error":
            print("ramp: scaling_max_freq not restored: %s" % detail, file=sys.stderr)
        elif state == "foreign":
            print("ramp: scaling_max_freq reads %s kHz set by another writer, left in place"
                  % detail, file=sys.stderr)


if __name__ == "__main__":
    sys.exit(main())
