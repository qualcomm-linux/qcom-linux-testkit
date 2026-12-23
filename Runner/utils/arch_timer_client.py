#!/usr/bin/env python3
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
"""Arm architected timer probes through the clock and timer uAPI.

  monotonic --samples N           read CLOCK_MONOTONIC_RAW back to back and
                                  report any backward step
  cross-cpu --cpus LIST           ping-pong clock readings between pinned
                                  processes on every CPU pair; a reading taken
                                  after seeing the other CPU's reading must not
                                  be smaller
  rate --rtc DEV | --ntp          measure CLOCK_MONOTONIC_RAW, which advances
                                  at the registered counter rate, against the
                                  second edges of an RTC or the NTP frequency
                                  correction of the kernel (saturated=1 when
                                  that correction sits at the +/-500 ppm
                                  kernel clamp)
  latency --cpus LIST --mode M    wakeup latency of absolute clock_nanosleep()
                                  or of a periodic timerfd, pinned per CPU

cross-cpu and latency end with an XCPU-SUMMARY or LAT-SUMMARY line of the
KPIs over all CPUs, for callers and direct use.

Every command prints one "<TAG> key=value ..." line per result on stdout and
exits 0 when it could measure, 1 on a failed check it decides itself (a
backward step) and 2 when it could not run (unusable device, no affinity).
Thresholds are judged by the caller. Errors name the errno on stderr.
"""

import argparse
import ctypes
import errno
import mmap
import os
import signal
import struct
import sys
import time

MASK64 = (1 << 64) - 1
CLOCK_MONOTONIC = time.CLOCK_MONOTONIC
CLOCK_MONOTONIC_RAW = time.CLOCK_MONOTONIC_RAW
TIMER_ABSTIME = 1
TFD_CLOEXEC = 0o2000000
STA_UNSYNC = 0x0040
TIME_ERROR = 5
NTP_MAXFREQ_PPM = 500  # MAXFREQ, 500000 ns/s, in include/linux/timex.h
PR_SET_TIMERSLACK = 29


class Timespec(ctypes.Structure):
    _fields_ = [("tv_sec", ctypes.c_long), ("tv_nsec", ctypes.c_long)]


class Itimerspec(ctypes.Structure):
    _fields_ = [("it_interval", Timespec), ("it_value", Timespec)]


class Timex(ctypes.Structure):
    # Leading members of struct timex (include/uapi/linux/timex.h); the
    # padding covers the remaining members so the kernel never writes past it.
    _fields_ = [
        ("modes", ctypes.c_uint),
        ("offset", ctypes.c_long),
        ("freq", ctypes.c_long),
        ("maxerror", ctypes.c_long),
        ("esterror", ctypes.c_long),
        ("status", ctypes.c_int),
        ("pad", ctypes.c_char * 256),
    ]


LIBC = ctypes.CDLL(None, use_errno=True)


def raw_ns():
    return time.clock_gettime_ns(CLOCK_MONOTONIC_RAW)


def die(code, message):
    sys.stderr.write("arch_timer_client: %s\n" % message)
    sys.exit(code)


def parse_cpus(text):
    cpus = []
    for part in text.split(","):
        part = part.strip()
        if not part:
            continue
        if "-" in part:
            low, high = part.split("-", 1)
            cpus.extend(range(int(low), int(high) + 1))
        else:
            cpus.append(int(part))
    if not cpus:
        raise argparse.ArgumentTypeError("empty CPU list")
    return sorted(set(cpus))


def current_cpu():
    getcpu = getattr(LIBC, "sched_getcpu", None)
    if getcpu is not None:
        getcpu.restype = ctypes.c_int
        value = getcpu()
        if value >= 0:
            return value
    with open("/proc/self/stat", "r", encoding="ascii") as stat:
        fields = stat.read().rsplit(")", 1)[1].split()
    return int(fields[36])


def pin(cpu):
    """Restrict this process to one CPU and return the CPU it then ran on."""
    os.sched_setaffinity(0, {cpu})
    time.sleep(0.001)
    return current_cpu()


def percentile(sorted_values, fraction):
    if not sorted_values:
        return 0
    index = int(round(fraction * (len(sorted_values) - 1)))
    return sorted_values[min(max(index, 0), len(sorted_values) - 1)]


# monotonic ---------------------------------------------------------------

def cmd_monotonic(args):
    prev = raw_ns()
    first = prev
    steps = 0
    bad = ""
    done = 1
    for done in range(1, args.samples):
        cur = raw_ns()
        if cur < prev:
            bad = "sample %d read %d after %d" % (done, cur, prev)
            break
        if cur > prev:
            steps += 1
        prev = cur
    print("MONO samples=%d steps=%d span_ns=%d backward=%d detail=%s"
          % (done + 1, steps, prev - first, 1 if bad else 0, (bad or "none").replace(" ", "_")))
    return 1 if bad else 0


# cross-cpu ---------------------------------------------------------------

def slot_write(buf, offset, value):
    struct.pack_into("<QQ", buf, offset, value, ~value & MASK64)


def slot_read(buf, offset):
    """Return the slot value, or None while a write is only half visible."""
    value, check = struct.unpack_from("<QQ", buf, offset)
    if check != (~value & MASK64):
        return None
    return value


def wait_new(buf, offset, last, deadline, watch_pid=None, child=None):
    # watch_pid: give up when that parent is gone. child: a one-element
    # list holding the peer pid; when the peer exits it is reaped here and
    # the list gets its wait status appended so the caller can report why.
    spins = 0
    while True:
        value = slot_read(buf, offset)
        if value is not None and value != last:
            return value
        spins += 1
        if spins & 0xfff == 0:
            if time.monotonic() > deadline:
                return None
            if watch_pid is not None and os.getppid() != watch_pid:
                return None
            if child is not None:
                done, wstatus = os.waitpid(child[0], os.WNOHANG)
                if done:
                    child.append(wstatus)
                    # Its last answer may have landed just before it exited.
                    value = slot_read(buf, offset)
                    if value is not None and value != last:
                        return value
                    return None


def pingpong_child(buf, cpu, clock_id, rounds, deadline, parent):
    # Child: wait for the parent's reading, read the clock, check, answer.
    try:
        ran = pin(cpu)
    except OSError:
        os._exit(3)
    if ran != cpu:
        os._exit(4)
    last = 0
    worst = 0
    backward = 0
    min_delta = None
    for _ in range(rounds):
        seen = wait_new(buf, 0, last, deadline, parent)
        if seen is None:
            os._exit(5)
        last = seen
        now = time.clock_gettime_ns(clock_id)
        delta = now - seen
        if delta < 0:
            backward += 1
            worst = min(worst, delta)
        if min_delta is None or delta < min_delta:
            min_delta = delta
        slot_write(buf, 64, now if now != 0 else 1)
    struct.pack_into("<qqq", buf, 128, backward, worst, min_delta if min_delta is not None else 0)
    os._exit(0)


def pingpong_pair(cpu_a, cpu_b, clock_id, rounds, deadline):
    buf = mmap.mmap(-1, 4096, flags=mmap.MAP_SHARED | mmap.MAP_ANONYMOUS)
    slot_write(buf, 0, 0)
    slot_write(buf, 64, 0)
    parent = os.getpid()
    pid = os.fork()
    if pid == 0:
        pingpong_child(buf, cpu_b, clock_id, rounds, deadline, parent)
    result = {"a": cpu_a, "b": cpu_b, "status": "ok", "backward": 0, "worst_ns": 0,
              "min_ab_ns": 0, "min_ba_ns": 0, "rounds": 0}
    completed = False
    wstatus = 0
    child = [pid]
    try:
        try:
            ran = pin(cpu_a)
        except OSError as error:
            result["status"] = "affinity-error-cpu%d-%s" % (cpu_a, errno.errorcode.get(error.errno, error.errno))
            return result
        if ran != cpu_a:
            result["status"] = "pin-failed-cpu%d-ran-on-%d" % (cpu_a, ran)
            return result
        last = 0
        min_ba = None
        for done in range(rounds):
            now = time.clock_gettime_ns(clock_id)
            slot_write(buf, 0, now if now != 0 else 1)
            answer = wait_new(buf, 64, last, deadline, child=child)
            if answer is None:
                if len(child) > 1:
                    result["status"] = "child-exited-after-%d-rounds" % done
                else:
                    result["status"] = "stalled-after-%d-rounds" % done
                break
            last = answer
            after = time.clock_gettime_ns(clock_id)
            delta = after - answer
            if delta < 0:
                result["backward"] += 1
                result["worst_ns"] = min(result["worst_ns"], delta)
            if min_ba is None or delta < min_ba:
                min_ba = delta
            result["rounds"] = done + 1
        result["min_ba_ns"] = min_ba if min_ba is not None else 0
        completed = result["status"] == "ok"
    finally:
        if len(child) > 1:
            wstatus = child[1]
        elif completed:
            _, wstatus = os.waitpid(pid, 0)
        else:
            _, wstatus = _kill_child(pid)
    code = os.WEXITSTATUS(wstatus) if os.WIFEXITED(wstatus) else 128
    if (result["status"] == "ok" or len(child) > 1) and code != 0:
        # The child's own exit reason is more precise than "stalled".
        result["status"] = {3: "child-affinity-error", 4: "child-pin-failed",
                            5: "child-stalled"}.get(code, "child-exit-%d" % code)
    if result["status"] == "ok":
        backward, worst, min_ab = struct.unpack_from("<qqq", buf, 128)
        result["backward"] += backward
        result["worst_ns"] = min(result["worst_ns"], worst)
        result["min_ab_ns"] = min_ab
    buf.close()
    return result


def _kill_child(pid):
    try:
        os.kill(pid, signal.SIGKILL)
    except OSError:
        pass
    return os.waitpid(pid, 0)


def cmd_cross_cpu(args):
    deadline = time.monotonic() + args.timeout
    clocks = [("raw", CLOCK_MONOTONIC_RAW), ("mono", CLOCK_MONOTONIC)]
    failed = 0
    incomplete = 0
    pairs = [(a, b) for i, a in enumerate(args.cpus) for b in args.cpus[i + 1:]]
    best = None
    worst = None
    worst_pair = "-"
    runs_ok = 0
    for cpu_a, cpu_b in pairs:
        for name, clock_id in clocks:
            if time.monotonic() > deadline:
                print("XCPU a=%d b=%d clock=%s status=deadline rounds=0 backward=0 worst_ns=0"
                      " min_ab_ns=0 min_ba_ns=0" % (cpu_a, cpu_b, name))
                incomplete += 1
                continue
            res = pingpong_pair(cpu_a, cpu_b, clock_id, args.rounds, deadline)
            print("XCPU a=%d b=%d clock=%s status=%s rounds=%d backward=%d worst_ns=%d"
                  " min_ab_ns=%d min_ba_ns=%d"
                  % (cpu_a, cpu_b, name, res["status"], res["rounds"], res["backward"],
                     res["worst_ns"], res["min_ab_ns"], res["min_ba_ns"]))
            sys.stdout.flush()
            if res["backward"]:
                failed += 1
            elif res["status"] != "ok":
                incomplete += 1
            else:
                runs_ok += 1
                # The smallest forward hand-off delay in each direction bounds
                # the offset between the two CPUs this method could still miss.
                hi = max(res["min_ab_ns"], res["min_ba_ns"])
                lo = min(res["min_ab_ns"], res["min_ba_ns"])
                if worst is None or hi > worst:
                    worst = hi
                    worst_pair = "%d/%d" % (cpu_a, cpu_b)
                if best is None or lo < best:
                    best = lo
    print("XCPU-SUMMARY runs=%d runs_ok=%d backward_runs=%d incomplete_runs=%d"
          " min_handoff_ns=%d max_undetectable_offset_ns=%d worst_pair=%s"
          % (len(pairs) * len(clocks), runs_ok, failed, incomplete,
             best if best is not None else -1, worst if worst is not None else -1, worst_pair))
    if failed:
        return 1
    return 2 if incomplete else 0


# rate --------------------------------------------------------------------

class RtcReader:
    """Read whole RTC seconds through RTC_RD_TIME, or sysfs since_epoch."""

    def __init__(self, device, sysfs):
        self.fd = None
        self.path = sysfs
        self.method = "sysfs"
        self.rtc = None
        if device:
            sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
            sys.dont_write_bytecode = True
            import rtc_validation_runner as rtc  # pylint: disable=import-outside-toplevel
            self.rtc = rtc
            try:
                self.fd = os.open(device, os.O_RDONLY | getattr(os, "O_CLOEXEC", 0))
                self.method = "ioctl"
            except OSError as error:
                if not sysfs:
                    raise
                sys.stderr.write("arch_timer_client: %s: %s, using %s\n"
                                 % (device, os.strerror(error.errno), sysfs))
        if self.fd is None:
            self.sysfs_fd = os.open(sysfs, os.O_RDONLY)

    def read(self):
        if self.fd is not None:
            value = self.rtc.ioctl_read(self.fd, self.rtc.RTC_RD_TIME, self.rtc.RtcTime)
            return self.rtc.rtc_to_epoch(value)
        return int(os.pread(self.sysfs_fd, 64, 0).decode("ascii").strip())

    def edge(self, timeout_s):
        """Return (seconds, edge_ns, half_width_ns, reads) of the next second edge.

        The edge lies between the start of the last read that returned the old
        second and the end of the first read that returned the new one.
        """
        limit = raw_ns() + int(timeout_s * 1e9)
        start = raw_ns()
        old = self.read()
        reads = 1
        while True:
            begin = raw_ns()
            value = self.read()
            end = raw_ns()
            reads += 1
            if value != old:
                if value != old + 1:
                    raise RuntimeError("RTC stepped from %d to %d between two reads" % (old, value))
                return value, (start + end) // 2, (end - start) // 2, reads
            start = begin
            if end > limit:
                raise RuntimeError("RTC second did not change within %.1f s" % timeout_s)


def sleep_until_raw(target_ns):
    while True:
        left = target_ns - raw_ns()
        if left <= 0:
            return
        time.sleep(min(left / 1e9, 1.0))


def rate_rtc(args):
    reader = RtcReader(args.rtc, args.sysfs)
    timing = []
    for _ in range(20):
        begin = raw_ns()
        reader.read()
        timing.append(raw_ns() - begin)
    timing.sort()
    raw0, mono0 = raw_ns(), time.clock_gettime_ns(CLOCK_MONOTONIC)
    sec0, edge0, half0, _ = reader.edge(2.5)
    mid_target = edge0 + (args.window // 2) * 1000000000 - 150000000
    sleep_until_raw(mid_target)
    secm, edgem, halfm, _ = reader.edge(2.5)
    end_target = edge0 + args.window * 1000000000 - 150000000
    sleep_until_raw(end_target)
    sec1, edge1, half1, _ = reader.edge(2.5)
    raw1, mono1 = raw_ns(), time.clock_gettime_ns(CLOCK_MONOTONIC)

    def ppm(rtc_s, raw_span, half_sum):
        if rtc_s <= 0:
            return 0.0, 0.0
        return ((raw_span / (rtc_s * 1e9)) - 1.0) * 1e6, half_sum / (rtc_s * 1e9) * 1e6

    total, total_unc = ppm(sec1 - sec0, edge1 - edge0, half0 + half1)
    first, first_unc = ppm(secm - sec0, edgem - edge0, half0 + halfm)
    second, second_unc = ppm(sec1 - secm, edge1 - edgem, halfm + half1)
    raw_span = edge1 - edge0
    # CLOCK_MONOTONIC carries the NTP frequency correction, RAW does not.
    mono_vs_raw = ((mono1 - mono0) / (raw1 - raw0) - 1.0) * 1e6 if raw1 > raw0 else 0.0
    print("RATE source=rtc method=%s rtc_seconds=%d raw_ns=%d ppm=%.2f unc_ppm=%.2f"
          " first_ppm=%.2f first_unc_ppm=%.2f second_ppm=%.2f second_unc_ppm=%.2f"
          " edge_unc_us=%.1f,%.1f,%.1f rtc_read_us=%.1f mono_vs_raw_ppm=%.2f ntp_sync=%d"
          % (reader.method, sec1 - sec0, raw_span, total, total_unc, first, first_unc,
             second, second_unc, half0 / 1e3, halfm / 1e3, half1 / 1e3,
             percentile(timing, 0.5) / 1e3, mono_vs_raw, 1 if ntp_state()[0] else 0))
    return 0


def ntp_state():
    tx = Timex()
    tx.modes = 0
    state = LIBC.adjtimex(ctypes.byref(tx))
    if state < 0:
        return False, 0.0, -1
    synced = state != TIME_ERROR and not tx.status & STA_UNSYNC
    return synced, tx.freq / 65536.0, tx.status


def rate_ntp(_args):
    synced, freq_ppm, status = ntp_state()
    if not synced:
        print("RATE source=ntp synced=0 status=0x%x" % (status & 0xffffffff))
        return 2
    # The kernel speeds the clock up by freq_ppm to keep it on the NTP
    # reference, so the counter itself runs freq_ppm slow. kernel/time/ntp.c
    # clamps the correction to +/-MAXFREQ (include/linux/timex.h), so a
    # correction at the clamp only says the counter is off by that much or
    # more: report it as saturated for the caller to judge.
    saturated = 1 if abs(freq_ppm) >= NTP_MAXFREQ_PPM - 0.1 else 0
    print("RATE source=ntp synced=1 status=0x%x ppm=%.2f unc_ppm=0.00 saturated=%d limit_ppm=%d"
          % (status, -freq_ppm, saturated, NTP_MAXFREQ_PPM))
    return 0


def cmd_rate(args):
    if args.ntp:
        return rate_ntp(args)
    try:
        return rate_rtc(args)
    except (OSError, RuntimeError, ValueError) as error:
        detail = error.strerror if isinstance(error, OSError) and error.strerror else str(error)
        name = errno.errorcode.get(getattr(error, "errno", 0) or 0, "")
        print("RATE source=rtc status=error detail=%s" % ("%s:%s" % (name, detail) if name else detail).replace(" ", "_"))
        return 2


# latency -----------------------------------------------------------------

def set_policy(priority):
    # Without this a SCHED_OTHER sleeper wakes up to 50 us late by design.
    prctl = LIBC.prctl
    prctl.argtypes = [ctypes.c_int, ctypes.c_ulong, ctypes.c_ulong, ctypes.c_ulong, ctypes.c_ulong]
    if prctl(PR_SET_TIMERSLACK, 1, 0, 0, 0) != 0:
        sys.stderr.write("arch_timer_client: PR_SET_TIMERSLACK failed, timer slack stays in the samples\n")
    if priority <= 0:
        return "other"
    try:
        os.sched_setscheduler(0, os.SCHED_FIFO, os.sched_param(priority))
        return "fifo:%d" % priority
    except (OSError, AttributeError) as error:
        sys.stderr.write("arch_timer_client: SCHED_FIFO %d unavailable (%s), using SCHED_OTHER\n"
                         % (priority, error))
        return "other"


def measure_nanosleep(interval_ns, loops):
    clock_nanosleep = LIBC.clock_nanosleep
    clock_nanosleep.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.POINTER(Timespec), ctypes.c_void_p]
    target = Timespec()
    samples = []
    early = 0
    missed = 0
    nxt = time.clock_gettime_ns(CLOCK_MONOTONIC) + interval_ns
    for _ in range(loops):
        target.tv_sec, target.tv_nsec = divmod(nxt, 1000000000)
        while True:
            ret = clock_nanosleep(CLOCK_MONOTONIC, TIMER_ABSTIME, ctypes.byref(target), None)
            if ret != errno.EINTR:
                break
        if ret != 0:
            raise OSError(ret, os.strerror(ret))
        now = time.clock_gettime_ns(CLOCK_MONOTONIC)
        lat = now - nxt
        if lat < 0:
            early += 1
        samples.append(lat)
        nxt += interval_ns
        if now >= nxt:
            # Woke after the next deadline already passed: count it and
            # restart from now, as cyclictest does, instead of chasing it.
            missed += (now - nxt) // interval_ns + 1
            nxt = now + interval_ns
    return samples, early, missed


def measure_timerfd(interval_ns, loops):
    create = LIBC.timerfd_create
    create.argtypes = [ctypes.c_int, ctypes.c_int]
    settime = LIBC.timerfd_settime
    settime.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.POINTER(Itimerspec), ctypes.c_void_p]
    fd = create(CLOCK_MONOTONIC, TFD_CLOEXEC)
    if fd < 0:
        err = ctypes.get_errno()
        raise OSError(err, "timerfd_create: " + os.strerror(err))
    try:
        first = time.clock_gettime_ns(CLOCK_MONOTONIC) + interval_ns
        spec = Itimerspec()
        spec.it_value.tv_sec, spec.it_value.tv_nsec = divmod(first, 1000000000)
        spec.it_interval.tv_sec, spec.it_interval.tv_nsec = divmod(interval_ns, 1000000000)
        if settime(fd, TIMER_ABSTIME, ctypes.byref(spec), None) != 0:
            err = ctypes.get_errno()
            raise OSError(err, "timerfd_settime: " + os.strerror(err))
        samples = []
        early = 0
        missed = 0
        expirations = 0
        for _ in range(loops):
            count = struct.unpack("<Q", os.read(fd, 8))[0]
            now = time.clock_gettime_ns(CLOCK_MONOTONIC)
            expirations += count
            missed += count - 1
            # Latency counts from the oldest expiry this read reports, so a
            # wakeup N periods late is N periods of latency, not under one.
            expiry = first + (expirations - count) * interval_ns
            lat = now - expiry
            if lat < 0:
                early += 1
            samples.append(lat)
        return samples, early, missed
    finally:
        os.close(fd)


def cmd_latency(args):
    interval_ns = args.interval_us * 1000
    policy = set_policy(args.priority)
    status = 0
    worst_p99 = None
    worst_cpu = -1
    for cpu in args.cpus:
        try:
            ran = pin(cpu)
        except OSError as error:
            print("LAT cpu=%d mode=%s status=affinity-%s" % (cpu, args.mode, errno.errorcode.get(error.errno, error.errno)))
            status = 2
            continue
        if ran != cpu:
            print("LAT cpu=%d mode=%s status=ran-on-cpu%d" % (cpu, args.mode, ran))
            status = 2
            continue
        measure = measure_nanosleep if args.mode == "nanosleep" else measure_timerfd
        try:
            measure(interval_ns, 10)
            samples, early, missed = measure(interval_ns, args.loops)
        except OSError as error:
            print("LAT cpu=%d mode=%s status=error-%s" % (cpu, args.mode, errno.errorcode.get(error.errno, error.errno)))
            status = 2
            continue
        ran_after = current_cpu()
        ordered = sorted(samples)
        print("LAT cpu=%d mode=%s status=ok policy=%s interval_us=%d samples=%d min_us=%.1f"
              " avg_us=%.1f p50_us=%.1f p90_us=%.1f p99_us=%.1f p999_us=%.1f max_us=%.1f"
              " early=%d missed=%d ran_on=%d"
              % (cpu, args.mode, policy, args.interval_us, len(ordered), ordered[0] / 1e3,
                 sum(ordered) / len(ordered) / 1e3, percentile(ordered, 0.5) / 1e3,
                 percentile(ordered, 0.9) / 1e3, percentile(ordered, 0.99) / 1e3,
                 percentile(ordered, 0.999) / 1e3, ordered[-1] / 1e3, early, missed, ran_after))
        sys.stdout.flush()
        p99 = percentile(ordered, 0.99)
        if worst_p99 is None or p99 > worst_p99:
            worst_p99 = p99
            worst_cpu = cpu
    print("LAT-SUMMARY mode=%s worst_p99_us=%.1f worst_cpu=%d"
          % (args.mode, worst_p99 / 1e3 if worst_p99 is not None else -1.0, worst_cpu))
    return status


def positive(text):
    value = int(text)
    if value <= 0:
        raise argparse.ArgumentTypeError("must be positive, got %s" % text)
    return value


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = parser.add_subparsers(dest="cmd", required=True)
    mono = sub.add_parser("monotonic")
    mono.add_argument("--samples", type=positive, default=200000)
    xcpu = sub.add_parser("cross-cpu")
    xcpu.add_argument("--cpus", type=parse_cpus, required=True)
    xcpu.add_argument("--rounds", type=positive, default=20000)
    xcpu.add_argument("--timeout", type=positive, default=300)
    rate = sub.add_parser("rate")
    rate.add_argument("--rtc", default="")
    rate.add_argument("--sysfs", default="", help="since_epoch fallback when DEV is unreadable")
    rate.add_argument("--ntp", action="store_true")
    rate.add_argument("--window", type=positive, default=30)
    lat = sub.add_parser("latency")
    lat.add_argument("--cpus", type=parse_cpus, required=True)
    lat.add_argument("--mode", choices=("nanosleep", "timerfd"), required=True)
    lat.add_argument("--interval-us", type=positive, default=1000)
    lat.add_argument("--loops", type=positive, default=2000)
    lat.add_argument("--priority", type=int, default=0)
    args = parser.parse_args()
    if args.cmd == "rate" and not args.ntp and not (args.rtc or args.sysfs):
        parser.error("rate needs --rtc, --sysfs or --ntp")
    signal.signal(signal.SIGTERM, lambda signum, frame: sys.exit(128 + signum))
    handler = {"monotonic": cmd_monotonic, "cross-cpu": cmd_cross_cpu,
               "rate": cmd_rate, "latency": cmd_latency}[args.cmd]
    return handler(args)


if __name__ == "__main__":
    sys.exit(main())
