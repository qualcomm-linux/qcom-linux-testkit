#!/usr/bin/env python3
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
"""Watchdog character-device client for the Linux watchdog uAPI.

  session --dev /dev/watchdogN --sysfs DIR [--rt-priority P]
      Open the watchdog (which arms it), then run one command per stdin line
      and answer each with one "OK key=value ..." or "ERR key=value ..." line
      on stdout. The first line answers the open itself. The watchdog is
      always stopped with the magic close (V) on "close", on stdin EOF, on
      SIGTERM, SIGINT, SIGHUP and on any internal error.

Session commands (the ioctls follow include/uapi/linux/watchdog.h and the
kselftest tools/testing/selftests/watchdog/watchdog-test.c options):

  info                         WDIOC_GETSUPPORT: identity, options, firmware
  get timeout|pretimeout|timeleft|bootstatus|status
  set timeout|pretimeout N [THEN]
                               WDIOC_SETTIMEOUT / WDIOC_SETPRETIMEOUT; the
                               reply adds the GET value, GETTIMELEFT and the
                               --sysfs timeout, pretimeout, timeleft and state
                               attributes read right after the ioctl; THEN is
                               set right after those reads, in the same
                               command (then_rc=OK or the errno name)
  setoptions disable|enable|N  WDIOC_SETOPTIONS (WDIOS_DISABLECARD 0x1,
                               WDIOS_ENABLECARD 0x2, or a raw value)
  ping                         write one byte (watchdog_write keepalive)
  keepalive                    WDIOC_KEEPALIVE
  feed MS                      ping every MS ms from a thread, 0 stops it
  feedstat                     pings sent by the feeder, the longest gap
                               between two consecutive pings since feed
                               started and the raw time of the ping that
                               opened it, the time since the last ping
  mark                         start a kernel log window for barkcount
  barkcount                    "watchdogN: pretimeout event" lines logged in
                               /dev/kmsg since the last mark
  barkwait MS [FEED_MS]        stop the feeder, wait without pinging for the
                               pretimeout event of this watchdog until MS ms
                               after the last ping, then ping at once and,
                               with FEED_MS, feed again. MS must end at
                               least 1 s before the timeout (the bite).
                               latency_ms is the event time minus the last
                               ping, both on CLOCK_MONOTONIC_RAW
  clocks                       CLOCK_MONOTONIC_RAW and CLOCK_BOOTTIME in ms
  close                        magic close and exit

Kernel log times are /dev/kmsg record times (local_clock). They are put on
CLOCK_MONOTONIC_RAW through the offset of a marker record written to
/dev/kmsg right after a raw clock read. Errors carry errno names. Exit status:
0 after a clean close, 1 when the magic close write failed, 2 when the device
could not be opened or the arguments are invalid.
"""

import argparse
import errno
import fcntl
import os
import re
import select
import signal
import struct
import sys
import threading
import time

IOC_WRITE = 1
IOC_READ = 2


def _ioc(direction, nr, size):
    return (direction << 30) | (size << 16) | (ord("W") << 8) | nr


WATCHDOG_INFO_SIZE = 40  # __u32 options, __u32 firmware_version, __u8 identity[32]
WDIOC_GETSUPPORT = _ioc(IOC_READ, 0, WATCHDOG_INFO_SIZE)
WDIOC_GETSTATUS = _ioc(IOC_READ, 1, 4)
WDIOC_GETBOOTSTATUS = _ioc(IOC_READ, 2, 4)
WDIOC_SETOPTIONS = _ioc(IOC_READ, 4, 4)
WDIOC_KEEPALIVE = _ioc(IOC_READ, 5, 4)
WDIOC_SETTIMEOUT = _ioc(IOC_READ | IOC_WRITE, 6, 4)
WDIOC_GETTIMEOUT = _ioc(IOC_READ, 7, 4)
WDIOC_SETPRETIMEOUT = _ioc(IOC_READ | IOC_WRITE, 8, 4)
WDIOC_GETPRETIMEOUT = _ioc(IOC_READ, 9, 4)
WDIOC_GETTIMELEFT = _ioc(IOC_READ, 10, 4)

GET_IOCTLS = {
    "timeout": WDIOC_GETTIMEOUT,
    "pretimeout": WDIOC_GETPRETIMEOUT,
    "timeleft": WDIOC_GETTIMELEFT,
    "bootstatus": WDIOC_GETBOOTSTATUS,
    "status": WDIOC_GETSTATUS,
}
SET_IOCTLS = {"timeout": WDIOC_SETTIMEOUT, "pretimeout": WDIOC_SETPRETIMEOUT}
OPTIONS = {"disable": 0x1, "enable": 0x2}


def raw_ms():
    return time.clock_gettime(time.CLOCK_MONOTONIC_RAW) * 1000.0


def errname(code):
    """errno name; ENOTSUP and EOPNOTSUPP share a number on Linux, and the
    kernel returns EOPNOTSUPP."""
    if code == getattr(errno, "EOPNOTSUPP", None):
        return "EOPNOTSUPP"
    return errno.errorcode.get(code, "E%s" % code)


def err_text(exc):
    code = exc.errno if exc.errno is not None else 0
    return "errno=%s code=%d msg=%s" % (
        errname(code), code,
        (exc.strerror or "unknown").replace(" ", "_"))


def reply(text):
    sys.stdout.write(text + "\n")
    sys.stdout.flush()


class KernelLog:
    """Reader of /dev/kmsg records, positioned at the end of the log.

    Every record read is scanned for "<pattern>" and the kernel times of the
    matching records are kept in barks, so no reader loses an event that
    another one consumed.
    """

    def __init__(self, pattern):
        self.pattern = pattern
        self.fd = None
        self.offset_ms = None
        self.window_ms = 0.0
        self.barks = []
        self.error = ""
        try:
            self.fd = os.open("/dev/kmsg", os.O_RDONLY | os.O_NONBLOCK)
            os.lseek(self.fd, 0, os.SEEK_END)
        except OSError as exc:
            self.fd = None
            self.error = err_text(exc)

    def poll(self, wait_ms=0.0, token=None):
        """Read the records available, waiting up to wait_ms for the first.

        Returns the kernel time of the record that contains token, or None.
        """
        if self.fd is None:
            return None
        poller = select.poll()
        poller.register(self.fd, select.POLLIN)
        waited = False
        found = None
        while True:
            try:
                data = os.read(self.fd, 8192)
            except OSError as exc:
                if exc.errno == errno.EPIPE:
                    continue
                if exc.errno != errno.EAGAIN:
                    self.error = err_text(exc)
                    return found
                if waited or wait_ms <= 0:
                    return found
                waited = True
                poller.poll(max(1, int(wait_ms)))
                continue
            waited = True
            head, _, text = data.decode("utf-8", "replace").partition(";")
            fields = head.split(",")
            if len(fields) < 3 or not fields[2].isdigit():
                continue
            kernel_ms = int(fields[2]) / 1000.0
            text = text.split("\n", 1)[0]
            if self.pattern in text:
                self.barks.append(kernel_ms)
            if token is not None and token in text:
                found = kernel_ms

    def calibrate(self):
        """Set offset_ms (kernel time - raw time) and window_ms from a marker."""
        if self.fd is None:
            return False
        token = "testkit-watchdog-client mark %d %.3f" % (os.getpid(), raw_ms())
        before = raw_ms()
        try:
            with open("/dev/kmsg", "w") as kmsg:
                kmsg.write(token + "\n")
        except OSError as exc:
            self.error = "kmsg write " + err_text(exc)
            return False
        after = raw_ms()
        deadline = after + 2000.0
        while raw_ms() < deadline:
            kernel_ms = self.poll(100.0, token)
            if kernel_ms is not None:
                self.offset_ms = kernel_ms - (before + after) / 2.0
                self.window_ms = kernel_ms
                return True
        self.error = "marker record not read back from /dev/kmsg"
        return False

    def barks_since(self, kernel_ms):
        return [k for k in self.barks if k > kernel_ms]


class Session:
    def __init__(self, args):
        self.args = args
        self.fd = None
        self.lock = threading.RLock()
        self.feed_ms = 0
        self.feed_event = threading.Event()
        self.feed_stop = threading.Event()
        self.feeder = None
        self.feed_pings = 0
        self.feed_max_gap_ms = 0.0
        self.feed_gap_start_ms = 0.0
        self.last_ping_ms = None
        self.timeout = 0
        self.wdt_id = None
        match = re.search(r"watchdog(\d+)/*$", args.sysfs)
        self.wdt_id = match.group(1) if match else "?"
        self.klog = KernelLog("watchdog%s: pretimeout event" % self.wdt_id)

    # --- device primitives -------------------------------------------------
    def ioctl_int(self, request, value=0):
        buf = bytearray(struct.pack("i", value))
        with self.lock:
            fcntl.ioctl(self.fd, request, buf, True)
        return struct.unpack("i", bytes(buf))[0]

    def ping(self):
        with self.lock:
            os.write(self.fd, b".")
            now = raw_ms()
            if self.last_ping_ms is not None:
                gap = now - self.last_ping_ms
                if gap > self.feed_max_gap_ms:
                    self.feed_max_gap_ms = gap
                    self.feed_gap_start_ms = self.last_ping_ms
            self.last_ping_ms = now
        return now

    def magic_close(self):
        if self.fd is None:
            return True
        self.stop_feeder()
        ok = True
        try:
            with self.lock:
                os.write(self.fd, b"V")
        except OSError:
            ok = False
        try:
            os.close(self.fd)
        except OSError:
            ok = False
        self.fd = None
        return ok

    def sysfs(self, attr):
        if not self.args.sysfs:
            return None
        try:
            with open(os.path.join(self.args.sysfs, attr)) as handle:
                return handle.read().strip().replace(" ", "_")
        except OSError as exc:
            return "unreadable(%s)" % errname(exc.errno)

    # --- feeder ------------------------------------------------------------
    def feeder_loop(self):
        while not self.feed_stop.is_set():
            if not self.feed_event.wait(0.2):
                continue
            interval = self.feed_ms / 1000.0
            if interval <= 0:
                continue
            with self.lock:
                if self.feed_ms > 0 and self.feed_event.is_set() and self.fd is not None:
                    try:
                        self.ping()
                        self.feed_pings += 1
                    except OSError:
                        pass
            self.feed_stop.wait(interval)

    def start_feeder(self, interval_ms):
        with self.lock:
            self.feed_ms = interval_ms
            self.feed_max_gap_ms = 0.0
        if self.feeder is None:
            self.feeder = threading.Thread(target=self.feeder_loop, daemon=True)
            self.feeder.start()
        self.feed_event.set()

    def stop_feeder(self):
        # Under the lock, so no feeder ping follows the return.
        with self.lock:
            self.feed_event.clear()
            self.feed_ms = 0

    # --- commands ----------------------------------------------------------
    def cmd_info(self, _args):
        buf = bytearray(WATCHDOG_INFO_SIZE)
        with self.lock:
            fcntl.ioctl(self.fd, WDIOC_GETSUPPORT, buf, True)
        options, firmware = struct.unpack_from("II", buf)
        identity = bytes(buf[8:]).split(b"\0", 1)[0].decode("ascii", "replace")
        return "OK options=0x%x firmware=%d identity=%s" % (
            options, firmware, identity.replace(" ", "_") or "none")

    def cmd_get(self, args):
        if len(args) != 1 or args[0] not in GET_IOCTLS:
            return "ERR usage=get_" + "|".join(sorted(GET_IOCTLS))
        value = self.ioctl_int(GET_IOCTLS[args[0]])
        if args[0] == "timeout":
            self.timeout = value
        return "OK %s=%d" % (args[0], value)

    def cmd_set(self, args):
        if (len(args) not in (2, 3) or args[0] not in SET_IOCTLS or
                not all(a.isdigit() for a in args[1:])):
            return "ERR usage=set_timeout|pretimeout_N_[THEN]"
        name, value = args[0], int(args[1])
        try:
            result = self.ioctl_int(SET_IOCTLS[name], value)
        except OSError as exc:
            got = self.ioctl_int(GET_IOCTLS[name])
            return "ERR op=set_%s value=%d %s %s=%d%s" % (
                name, value, err_text(exc), name, got, self.state_fields())
        # Both reprogram qcom-wdt from the start, and a timeout change pings
        # an active watchdog (WDIOC_SETTIMEOUT).
        self.last_ping_ms = raw_ms()
        if name == "timeout":
            self.timeout = result
        got = self.ioctl_int(GET_IOCTLS[name])
        out = "OK op=set_%s value=%d returned=%d %s=%d%s" % (
            name, value, result, name, got, self.state_fields())
        if len(args) == 3:
            # THEN leaves a short timeout or an early bark within this one
            # command, without a round trip through the caller.
            then = int(args[2])
            try:
                then_result = self.ioctl_int(SET_IOCTLS[name], then)
                self.last_ping_ms = raw_ms()
                if name == "timeout":
                    self.timeout = then_result
                out += " then=%d then_rc=OK" % then
            except OSError as exc:
                out += " then=%d then_rc=%s" % (then, errname(exc.errno))
        return out

    def state_fields(self):
        try:
            timeleft = "%d" % self.ioctl_int(WDIOC_GETTIMELEFT)
        except OSError as exc:
            timeleft = errname(exc.errno)
        out = " ioctl_timeleft=%s" % timeleft
        try:
            out += " ioctl_timeout=%d ioctl_pretimeout=%d" % (
                self.ioctl_int(WDIOC_GETTIMEOUT), self.ioctl_int(WDIOC_GETPRETIMEOUT))
        except OSError as exc:
            out += " ioctl_get=%s" % errname(exc.errno)
        if self.args.sysfs:
            for attr in ("timeout", "pretimeout", "timeleft", "state"):
                if os.path.exists(os.path.join(self.args.sysfs, attr)):
                    out += " sysfs_%s=%s" % (attr, self.sysfs(attr))
        return out

    def cmd_setoptions(self, args):
        if len(args) != 1:
            return "ERR usage=setoptions_disable|enable|N"
        word = args[0]
        if word in OPTIONS:
            value = OPTIONS[word]
        elif word.isdigit():
            value = int(word)
        else:
            return "ERR usage=setoptions_disable|enable|N"
        try:
            self.ioctl_int(WDIOC_SETOPTIONS, value)
        except OSError as exc:
            return "ERR op=setoptions value=0x%x %s%s" % (value, err_text(exc), self.state_fields())
        if value & 0x2:
            self.last_ping_ms = raw_ms()
        return "OK op=setoptions value=0x%x%s" % (value, self.state_fields())

    def cmd_ping(self, _args):
        self.ping()
        return "OK op=ping" + self.state_fields()

    def cmd_keepalive(self, _args):
        self.ioctl_int(WDIOC_KEEPALIVE)
        with self.lock:
            self.last_ping_ms = raw_ms()
        return "OK op=keepalive" + self.state_fields()

    def cmd_feed(self, args):
        if len(args) != 1 or not args[0].isdigit():
            return "ERR usage=feed_MS"
        interval = int(args[0])
        if interval == 0:
            self.stop_feeder()
        else:
            self.start_feeder(interval)
        return "OK feed_ms=%d" % interval

    def cmd_feedstat(self, _args):
        since = -1.0
        if self.last_ping_ms is not None:
            since = raw_ms() - self.last_ping_ms
        return ("OK pings=%d max_gap_ms=%.0f gap_start_raw_ms=%.0f since_last_ms=%.0f "
                "feed_ms=%d raw_ms=%.0f" % (
                    self.feed_pings, self.feed_max_gap_ms, self.feed_gap_start_ms,
                    since, self.feed_ms, raw_ms()))

    def cmd_mark(self, _args):
        if not self.klog.calibrate():
            return "ERR op=mark kmsg=%s" % (self.klog.error or "unavailable").replace(" ", "_")
        return "OK op=mark offset_ms=%.3f" % self.klog.offset_ms

    def cmd_barkcount(self, _args):
        if self.klog.offset_ms is None:
            return "ERR op=barkcount reason=no_mark"
        self.klog.poll()
        events = self.klog.barks_since(self.klog.window_ms)
        times = ",".join("%.0f" % (k - self.klog.offset_ms) for k in events)
        return "OK barks=%d raw_ms=%s" % (len(events), times or "none")

    def cmd_barkwait(self, args):
        if len(args) not in (1, 2) or not all(a.isdigit() for a in args):
            return "ERR usage=barkwait_MS_[FEED_MS]"
        wait_ms = int(args[0])
        resume = int(args[1]) if len(args) == 2 else 0
        if self.timeout <= 0:
            self.timeout = self.ioctl_int(WDIOC_GETTIMEOUT)
        if wait_ms > self.timeout * 1000 - 1000:
            return "ERR op=barkwait reason=wait_%dms_not_1s_before_timeout_%ds" % (wait_ms, self.timeout)
        if not self.klog.calibrate():
            return "ERR op=barkwait kmsg=%s" % (self.klog.error or "unavailable").replace(" ", "_")
        self.stop_feeder()
        time.sleep(0.05)
        start = self.ping()
        window = self.klog.window_ms
        deadline = start + wait_ms
        events = []
        while not events:
            left = deadline - raw_ms()
            if left <= 0:
                break
            self.klog.poll(min(left, 200.0))
            events = self.klog.barks_since(window)
        # Restart the countdown at once, long before the bite.
        self.ping()
        waited = self.last_ping_ms - start
        if resume:
            self.start_feeder(resume)
        if not events:
            return "OK found=0 waited_ms=%.0f timeout=%d" % (waited, self.timeout)
        latency = events[0] - self.klog.offset_ms - start
        return "OK found=1 latency_ms=%.1f waited_ms=%.0f barks=%d timeout=%d" % (
            latency, waited, len(events), self.timeout)

    def cmd_clocks(self, _args):
        return "OK raw_ms=%.0f boottime_ms=%.0f" % (
            raw_ms(), time.clock_gettime(time.CLOCK_BOOTTIME) * 1000.0)

    COMMANDS = {
        "info": cmd_info, "get": cmd_get, "set": cmd_set,
        "setoptions": cmd_setoptions, "ping": cmd_ping,
        "keepalive": cmd_keepalive, "feed": cmd_feed,
        "feedstat": cmd_feedstat, "mark": cmd_mark,
        "barkcount": cmd_barkcount, "barkwait": cmd_barkwait,
        "clocks": cmd_clocks,
    }

    def run(self):
        try:
            self.fd = os.open(self.args.dev, os.O_WRONLY)
        except OSError as exc:
            reply("ERR op=open dev=%s %s" % (self.args.dev, err_text(exc)))
            return 2
        self.last_ping_ms = raw_ms()
        rt = "none"
        if self.args.rt_priority:
            try:
                os.sched_setscheduler(0, os.SCHED_FIFO, os.sched_param(self.args.rt_priority))
                rt = "SCHED_FIFO:%d" % self.args.rt_priority
            except OSError as exc:
                rt = "unavailable(%s)" % errname(exc.errno)
        reply("OK op=open dev=%s rt=%s kmsg=%s" % (
            self.args.dev, rt, "readable" if self.klog.fd is not None else
            (self.klog.error or "unavailable")))
        while True:
            line = sys.stdin.readline()
            if not line:
                break
            words = line.split()
            if not words:
                continue
            if words[0] == "close":
                ok = self.magic_close()
                reply("OK op=close magic=%s" % ("sent" if ok else "failed"))
                return 0 if ok else 1
            handler = self.COMMANDS.get(words[0])
            if handler is None:
                reply("ERR unknown_command=%s" % words[0])
                continue
            try:
                reply(handler(self, words[1:]))
            except OSError as exc:
                reply("ERR op=%s %s" % (words[0], err_text(exc)))
        return 0 if self.magic_close() else 1


def cmd_session(args):
    session = Session(args)

    def on_signal(signum, _frame):
        session.magic_close()
        sys.stderr.write("watchdog session: signal %d, magic close sent\n" % signum)
        os._exit(1)

    for signum in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP, signal.SIGPIPE):
        signal.signal(signum, on_signal)
    try:
        return session.run()
    finally:
        session.magic_close()


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n", 1)[0])
    sub = parser.add_subparsers(dest="command")
    session = sub.add_parser("session")
    session.add_argument("--dev", required=True)
    session.add_argument("--sysfs", required=True)
    session.add_argument("--rt-priority", type=int, default=0)
    args = parser.parse_args()
    if args.command == "session":
        return cmd_session(args)
    parser.print_usage(sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main())
