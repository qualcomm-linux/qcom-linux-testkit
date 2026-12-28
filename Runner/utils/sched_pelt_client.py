#!/usr/bin/env python3
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
"""CFS/PELT scheduler workloads with kernel-side evidence.

Subcommands print "key=value" lines on stdout and end with status=OK.
Exit codes: 0 OK, 2 usage or runtime error, 3 evidence unavailable.

  fairness  pinned busy tasks released behind a barrier, runtime sampled from
            /proc/<pid>/schedstat per CPU.
  periodic  one periodic run/sleep task, optionally pinned, with sleep
            accounting from /proc/self/sched or the sched_stat_sleep
            tracepoint, nr_migrations and util_avg.
"""
import argparse
import os
import re
import select
import signal
import sys
import time


class Unavailable(Exception):
    pass


def emit(key, value):
    sys.stdout.write("%s=%s\n" % (key, value))


def read_schedstat(pid):
    with open("/proc/%d/schedstat" % pid) as f:
        parts = f.read().split()
    return int(parts[0]), int(parts[1]), int(parts[2])


def read_sched(pid):
    """Return /proc/<pid>/sched as {key: float}, keys keep their prefix."""
    out = {}
    with open("/proc/%d/sched" % pid) as f:
        for line in f:
            if ":" not in line:
                continue
            key, _, val = line.partition(":")
            key = key.strip()
            val = val.strip()
            if re.match(r"^-?[0-9]+(\.[0-9]+)?$", val):
                out[key] = float(val)
    return out


def find_key(sched, suffix):
    for key in sched:
        if key == suffix or key.endswith("." + suffix):
            return key
    return None


def stat_cpu(pid):
    with open("/proc/%d/stat" % pid) as f:
        data = f.read()
    rest = data[data.rindex(")") + 2:].split()
    return int(rest[36])


def ratio_of(values):
    if not values or max(values) <= 0:
        return 0.0
    return min(values) / float(max(values))


def fmt_list(values, fmt="%d"):
    return ",".join(fmt % v for v in values)


def cmd_fairness(a):
    cpus = [int(x) for x in a.cpus.split(",") if x != ""]
    nices = [int(x) for x in a.nice.split(",") if x != ""]
    while len(nices) < a.tasks:
        nices.append(0)
    allowed = os.sched_getaffinity(0)
    for cpu in cpus:
        if cpu not in allowed:
            raise Unavailable("cpu%d is not in the affinity mask of this process" % cpu)
    if not os.path.exists("/proc/self/schedstat"):
        raise Unavailable("/proc/<pid>/schedstat missing (CONFIG_SCHED_INFO)")
    kids = []
    for cpu in cpus:
        for slot in range(a.tasks):
            ready_r, ready_w = os.pipe()
            go_r, go_w = os.pipe()
            pid = os.fork()
            if pid == 0:
                code = 1
                try:
                    signal.alarm(int(a.seconds) + 30)
                    os.sched_setaffinity(0, {cpu})
                    os.setpriority(os.PRIO_PROCESS, 0, nices[slot])
                    os.write(ready_w, b"r")
                    deadline = float(os.read(go_r, 64).decode())
                    while time.monotonic() < deadline:
                        pass
                    code = 0
                finally:
                    os._exit(code)
            os.close(ready_w)
            os.close(go_r)
            kids.append({"cpu": cpu, "slot": slot, "pid": pid,
                         "ready": ready_r, "go": go_w})
    try:
        for k in kids:
            r, _, _ = select.select([k["ready"]], [], [], 15)
            if not r or os.read(k["ready"], 1) != b"r":
                raise RuntimeError("worker pid %d on cpu%d not ready" % (k["pid"], k["cpu"]))
        start = time.monotonic()
        deadline = start + a.seconds + 1.0
        for k in kids:
            os.write(k["go"], ("%.6f" % deadline).encode())
        samples = [[read_schedstat(k["pid"])[0] for k in kids]]
        steps = max(1, int(round(a.seconds / a.interval)))
        for i in range(1, steps + 1):
            target = start + i * a.seconds / steps
            delay = target - time.monotonic()
            if delay > 0:
                time.sleep(delay)
            samples.append([read_schedstat(k["pid"])[0] for k in kids])
        waits = [read_schedstat(k["pid"])[1] for k in kids]
        end_cpus = [stat_cpu(k["pid"]) for k in kids]
        elapsed = time.monotonic() - start
    finally:
        for k in kids:
            try:
                os.kill(k["pid"], signal.SIGKILL)
            except OSError:
                pass
            try:
                os.waitpid(k["pid"], 0)
            except OSError:
                pass
            for fd in (k["ready"], k["go"]):
                try:
                    os.close(fd)
                except OSError:
                    pass
    emit("window_s", "%.3f" % elapsed)
    emit("steps", steps)
    emit("cpus", fmt_list(cpus))
    for cpu in cpus:
        idx = [n for n, k in enumerate(kids) if k["cpu"] == cpu]
        total = [samples[-1][n] - samples[0][n] for n in idx]
        half = [samples[-1][n] - samples[steps // 2][n] for n in idx]
        per_int = []
        for s in range(1, steps + 1):
            per_int.append(ratio_of([samples[s][n] - samples[s - 1][n] for n in idx]))
        p = "cpu.%d." % cpu
        emit(p + "pids", fmt_list([kids[n]["pid"] for n in idx]))
        emit(p + "nice", fmt_list([nices[kids[n]["slot"]] for n in idx]))
        emit(p + "runtime_ns", fmt_list(total))
        emit(p + "wait_ns", fmt_list([waits[n] for n in idx]))
        emit(p + "end_cpu", fmt_list([end_cpus[n] for n in idx]))
        emit(p + "ratio", "%.4f" % ratio_of(total))
        emit(p + "steady_ratio", "%.4f" % ratio_of(half))
        emit(p + "interval_ratios", fmt_list(per_int, "%.3f"))
        emit(p + "share_first_over_last",
             "%.4f" % (total[0] / float(total[-1]) if total[-1] > 0 else 0.0))


class Trace(object):
    """sched_stat_sleep tracepoint filtered to one pid, restored on exit."""

    def __init__(self, pid):
        self.dir = None
        for base in ("/sys/kernel/tracing", "/sys/kernel/debug/tracing"):
            if os.path.exists(base + "/events/sched/sched_stat_sleep/enable"):
                self.dir = base
                break
        if self.dir is None:
            raise Unavailable("tracefs sched_stat_sleep event not available")
        self.ev = self.dir + "/events/sched/sched_stat_sleep"
        self.pid = pid
        self.saved = {}

    def _read(self, path):
        with open(path) as f:
            return f.read().strip()

    def _write(self, path, val):
        with open(path, "w") as f:
            f.write(val)

    def start(self):
        try:
            for name in ("enable", "filter"):
                self.saved[self.ev + "/" + name] = self._read(self.ev + "/" + name)
            self.saved[self.dir + "/tracing_on"] = self._read(self.dir + "/tracing_on")
            self._write(self.ev + "/filter", "pid == %d" % self.pid)
            self._write(self.dir + "/tracing_on", "1")
            self._write(self.dir + "/trace", "")
            self._write(self.ev + "/enable", "1")
        except (IOError, OSError) as exc:
            self.stop()
            raise Unavailable("cannot configure tracefs: %s" % exc)

    def delays_ns(self):
        out = []
        pat = re.compile(r"pid=%d\b.*delay=(\d+)" % self.pid)
        with open(self.dir + "/trace") as f:
            for line in f:
                m = pat.search(line)
                if m:
                    out.append(int(m.group(1)))
        return out

    def stop(self):
        order = [self.ev + "/enable", self.ev + "/filter", self.dir + "/tracing_on"]
        for path in order:
            if path in self.saved:
                val = self.saved[path]
                if path.endswith("/filter") and val.startswith("none"):
                    val = "0"
                try:
                    self._write(path, val)
                except (IOError, OSError):
                    pass
        self.saved = {}


def busy_until(deadline):
    while time.monotonic() < deadline:
        pass


def cmd_periodic(a):
    if a.cpu >= 0:
        if a.cpu not in os.sched_getaffinity(0):
            raise Unavailable("cpu%d is not in the affinity mask" % a.cpu)
        os.sched_setaffinity(0, {a.cpu})
    pid = os.getpid()
    run_s = a.run_ms / 1000.0
    sleep_s = a.sleep_ms / 1000.0
    sched = read_sched(pid)
    k_mig = find_key(sched, "nr_migrations")
    k_util = find_key(sched, "avg.util_avg")
    k_sleep = find_key(sched, "sum_sleep_runtime")
    k_vol = find_key(sched, "nr_voluntary_switches")
    source = "none"
    tracer = None
    if a.sleep_source == "none":
        source = "none"
    elif a.sleep_ms > 0 and a.sleep_source in ("auto", "proc") and k_sleep:
        source = "proc"
    elif a.sleep_ms > 0 and a.sleep_source in ("auto", "trace"):
        tracer = Trace(pid)
        source = "trace"
    elif a.sleep_ms > 0:
        raise Unavailable("sum_sleep_runtime missing from /proc/self/sched")
    if a.need_sleep_stats and a.sleep_ms > 0 and source == "none":
        raise Unavailable("no sleep accounting source")
    if k_mig is None:
        raise Unavailable("se.nr_migrations missing from /proc/self/sched")
    for _ in range(a.warmup):
        t = time.monotonic()
        busy_until(t + run_s)
        if sleep_s > 0:
            time.sleep(sleep_s)
    try:
        if tracer:
            tracer.start()
        s0 = read_sched(pid)
        r0 = read_schedstat(pid)[0]
        t0 = time.monotonic()
        mid = None
        selfsleep = []
        for i in range(a.periods):
            t = time.monotonic()
            busy_until(t + run_s)
            if sleep_s > 0:
                ts = time.monotonic()
                time.sleep(sleep_s)
                selfsleep.append(time.monotonic() - ts)
            if i == a.periods // 2 - 1:
                mid = read_sched(pid)
        s1 = read_sched(pid)
        r1 = read_schedstat(pid)[0]
        t1 = time.monotonic()
        delays = tracer.delays_ns() if tracer else []
    finally:
        if tracer:
            tracer.stop()
    util_after = None
    if a.idle_after_ms > 0:
        time.sleep(a.idle_after_ms / 1000.0)
        sa = read_sched(pid)
        util_after = sa.get(k_util) if k_util else None
    emit("pid", pid)
    emit("periods", a.periods)
    emit("elapsed_s", "%.4f" % (t1 - t0))
    emit("duty_pct", "%.2f" % (100.0 * (r1 - r0) / 1e9 / (t1 - t0)))
    emit("sleep_source", source)
    if source == "proc":
        emit("kernel_sleep_total_ms", "%.6f" % (s1[k_sleep] - s0[k_sleep]))
        emit("kernel_sleep_mean_ms", "%.6f" % ((s1[k_sleep] - s0[k_sleep]) / a.periods))
        emit("kernel_sleep_events", int(s1[k_vol] - s0[k_vol]) if k_vol else -1)
    elif source == "trace":
        emit("kernel_sleep_events", len(delays))
        if delays:
            emit("kernel_sleep_mean_ms", "%.6f" % (sum(delays) / len(delays) / 1e6))
    if selfsleep:
        emit("self_sleep_mean_ms", "%.6f" % (1000.0 * sum(selfsleep) / len(selfsleep)))
    emit("migrations_total", int(s1[k_mig] - s0[k_mig]))
    if mid is not None:
        emit("migrations_first_half", int(mid[k_mig] - s0[k_mig]))
        emit("migrations_second_half", int(s1[k_mig] - mid[k_mig]))
    if k_util:
        emit("util_avg", int(s1[k_util]))
    if util_after is not None:
        emit("util_avg_after_idle", int(util_after))
    emit("end_cpu", stat_cpu(pid))


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    sub = ap.add_subparsers(dest="cmd")
    f = sub.add_parser("fairness")
    f.add_argument("--cpus", required=True)
    f.add_argument("--tasks", type=int, default=2)
    f.add_argument("--nice", default="0")
    f.add_argument("--seconds", type=float, default=10.0)
    f.add_argument("--interval", type=float, default=1.0)
    p = sub.add_parser("periodic")
    p.add_argument("--cpu", type=int, default=-1)
    p.add_argument("--run-ms", type=float, default=2.0)
    p.add_argument("--sleep-ms", type=float, default=14.0)
    p.add_argument("--periods", type=int, default=60)
    p.add_argument("--warmup", type=int, default=5)
    p.add_argument("--idle-after-ms", type=float, default=0.0)
    p.add_argument("--sleep-source", choices=("auto", "proc", "trace", "none"), default="auto")
    p.add_argument("--need-sleep-stats", action="store_true")
    a = ap.parse_args()
    if a.cmd is None:
        ap.print_usage(sys.stderr)
        return 2
    if a.cmd == "fairness" and (a.tasks < 2 or a.seconds <= 0 or a.interval <= 0):
        sys.stderr.write("fairness needs tasks>=2, seconds>0, interval>0\n")
        return 2
    if a.cmd == "periodic" and (a.periods < 2 or a.run_ms <= 0 or a.sleep_ms < 0):
        sys.stderr.write("periodic needs periods>=2, run-ms>0, sleep-ms>=0\n")
        return 2
    try:
        if a.cmd == "fairness":
            cmd_fairness(a)
        else:
            cmd_periodic(a)
    except Unavailable as exc:
        emit("status", "UNAVAILABLE")
        emit("reason", exc)
        return 3
    except Exception as exc:  # noqa: BLE001 - report every runtime failure
        emit("status", "ERROR")
        emit("reason", "%s: %s" % (type(exc).__name__, exc))
        return 2
    emit("status", "OK")
    return 0


if __name__ == "__main__":
    sys.exit(main())
