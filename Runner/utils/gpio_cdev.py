#!/usr/bin/env python3
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
"""GPIO character-device client for images without the libgpiod tools.

Uses the GPIO v2 uAPI of include/uapi/linux/gpio.h directly:

  detect                          gpiochipN [label] (N lines), one per chip
  info CHIP [OFFSET]              line N: used= direction= active_low= consumer=
  get CHIP OFFSET [-l] [-b BIAS]  request as input, print 0 or 1, release
  set CHIP OFFSET VALUE [-l]      request as output and hold until signalled
  hold CHIP OFFSET                request as input and hold until signalled
  mon CHIP OFFSET -n EVENTS       request both edges, print each event
  edgeprobe CHIP OFFSET...        request and release edge detection per line
  dtrefs NODE [--first N]         print the lines of a DT GPIO controller that
                                  the board DT configures, connects, hogs or
                                  names
  cycle LINE...                   request, reconfigure and release lines
  race CHIP OFFSET                contend for a line with other processes
  watch CHIP OFFSET               hold edge detection and count events
  kpi CHIP OFFSET                 time line request, get, set and release
  probe                           exit 0 when this client can run

LINE is CHIP:OFFSET:LEVEL:BIAS, the resting level 0 or 1 of an unused line
and the bias that holds it there (pull-up, pull-down or - to keep it). The
cycle, race, watch and kpi commands never drive a line away from LEVEL, see
the command help.

Errors are printed to stderr with the errno name and exit with status 1.
"""

import argparse
import errno
import fcntl
import os
import select
import signal
import struct
import sys
import time

CONSUMER = b"testkit-gpio-cdev"
NAME_SIZE = 32
LINES_MAX = 64
NUM_ATTRS_MAX = 10

FLAG_USED = 1 << 0
FLAG_ACTIVE_LOW = 1 << 1
FLAG_INPUT = 1 << 2
FLAG_OUTPUT = 1 << 3
FLAG_EDGE_RISING = 1 << 4
FLAG_EDGE_FALLING = 1 << 5
FLAG_BIAS_PULL_UP = 1 << 8
FLAG_BIAS_PULL_DOWN = 1 << 9
FLAG_BIAS_DISABLED = 1 << 10
EDGE_FLAGS = FLAG_EDGE_RISING | FLAG_EDGE_FALLING
ATTR_ID_OUTPUT_VALUES = 2
EVENT_RISING = 1
EVENT_FALLING = 2

CHIPINFO = struct.Struct("=32s32sI")
LINE_ATTR = "IIQ"
LINEINFO = struct.Struct("=32s32sIIQ" + LINE_ATTR * NUM_ATTRS_MAX + "4I")
CONFIG_ATTR = LINE_ATTR + "Q"
CONFIG = "QI5I" + CONFIG_ATTR * NUM_ATTRS_MAX
REQUEST = struct.Struct("=%dI32s" % LINES_MAX + CONFIG + "II5Ii")
VALUES = struct.Struct("=QQ")
EVENT = struct.Struct("=QIIII6I")


def _iowr(nr, size, read_only=False):
    direction = 2 if read_only else 3
    return (direction << 30) | (size << 16) | (0xB4 << 8) | nr


GET_CHIPINFO = _iowr(0x01, CHIPINFO.size, read_only=True)
GET_LINEINFO = _iowr(0x05, LINEINFO.size)
GET_LINE = _iowr(0x07, REQUEST.size)
GET_VALUES = _iowr(0x0E, VALUES.size)
SET_CONFIG = _iowr(0x0D, struct.calcsize("=" + CONFIG))
SET_VALUES = _iowr(0x0F, VALUES.size)


class GpioError(Exception):
    """An ioctl or open failed, carrying the operation for the message."""

    def __init__(self, what, err):
        super().__init__(what)
        self.what = what
        self.err = err


def _report(exc):
    name = errno.errorcode.get(exc.err, str(exc.err))
    print("gpio_cdev: %s failed: %s (%s)" % (exc.what, os.strerror(exc.err), name), file=sys.stderr)


def _cstr(raw):
    return raw.split(b"\0", 1)[0].decode("utf-8", "replace")


def _chip_path(chip):
    if not chip.startswith("gpiochip") or not chip[8:].isdigit():
        raise GpioError("chip name %s" % chip, errno.EINVAL)
    return "/dev/" + chip


def _ioctl(fd, request, buf, what):
    try:
        fcntl.ioctl(fd, request, buf, True)
    except OSError as exc:
        raise GpioError(what, exc.errno) from exc


def _open_chip(chip):
    try:
        return os.open(_chip_path(chip), os.O_RDWR | os.O_CLOEXEC)
    except OSError as exc:
        raise GpioError("open /dev/%s" % chip, exc.errno) from exc


def chip_info(fd, chip):
    buf = bytearray(CHIPINFO.size)
    _ioctl(fd, GET_CHIPINFO, buf, "chip info of %s" % chip)
    name, label, lines = CHIPINFO.unpack(buf)
    return _cstr(name), _cstr(label), lines


def line_info(fd, chip, offset):
    buf = bytearray(LINEINFO.size)
    struct.pack_into("=I", buf, 2 * NAME_SIZE, offset)
    _ioctl(fd, GET_LINEINFO, buf, "line info of %s:%d" % (chip, offset))
    fields = LINEINFO.unpack(buf)
    flags = fields[4]
    consumer = _cstr(fields[1]).replace(" ", "_") or "-"
    return "used=%d direction=%s active_low=%d consumer=%s" % (
        1 if flags & FLAG_USED else 0,
        "output" if flags & FLAG_OUTPUT else "input",
        1 if flags & FLAG_ACTIVE_LOW else 0,
        consumer,
    )


def _config_fields(flags, output_value):
    attrs = [0] * (len(CONFIG_ATTR) * NUM_ATTRS_MAX)
    num_attrs = 0
    if output_value is not None:
        attrs[0:4] = [ATTR_ID_OUTPUT_VALUES, 0, output_value & 1, 1]
        num_attrs = 1
    return [flags, num_attrs, 0, 0, 0, 0, 0] + attrs


def request_line(chip, offset, flags, output_value=None, chip_fd=None):
    """Request one line and return the line file descriptor."""
    fd = _open_chip(chip) if chip_fd is None else chip_fd
    try:
        offsets = [offset] + [0] * (LINES_MAX - 1)
        buf = bytearray(
            REQUEST.pack(
                *offsets,
                CONSUMER,
                *_config_fields(flags, output_value),
                1,
                0,
                0, 0, 0, 0, 0,
                0,
            )
        )
        _ioctl(fd, GET_LINE, buf, "request of %s:%d" % (chip, offset))
        return struct.unpack_from("=i", buf, REQUEST.size - 4)[0]
    finally:
        if chip_fd is None:
            os.close(fd)


def set_config(lfd, flags, output_value, what):
    """Reconfigure a held one-line request."""
    buf = bytearray(struct.pack("=" + CONFIG, *_config_fields(flags, output_value)))
    _ioctl(lfd, SET_CONFIG, buf, "reconfiguration of %s" % what)


def get_value(lfd, what):
    buf = bytearray(VALUES.pack(0, 1))
    _ioctl(lfd, GET_VALUES, buf, "read of %s" % what)
    return VALUES.unpack(buf)[0] & 1


def set_value(lfd, value, what):
    buf = bytearray(VALUES.pack(value & 1, 1))
    _ioctl(lfd, SET_VALUES, buf, "write of %s" % what)


def _now_ns():
    return time.monotonic_ns()


def _fd_count():
    try:
        return len(os.listdir("/proc/self/fd"))
    except OSError:
        return -1


def _wait_go(path):
    """Wait for the start file shared by concurrent workers to appear."""
    if not path:
        return
    print("ready", flush=True)
    while not os.path.exists(path):
        time.sleep(0.0005)


def _parse_line(spec):
    parts = spec.split(":")
    if len(parts) != 4 or not parts[1].isdigit() or parts[2] not in ("0", "1") or \
            parts[3] not in ("pull-up", "pull-down", "-"):
        raise argparse.ArgumentTypeError("line must be CHIP:OFFSET:LEVEL:BIAS, got %s" % spec)
    _chip_path(parts[0])
    return parts[0], int(parts[1]), int(parts[2]), parts[3]


def _bias_flag(bias):
    return BIAS_FLAGS.get(bias, 0)


def _consumer_of(chip_fd, chip, offset):
    buf = bytearray(LINEINFO.size)
    struct.pack_into("=I", buf, 2 * NAME_SIZE, offset)
    _ioctl(chip_fd, GET_LINEINFO, buf, "line info of %s:%d" % (chip, offset))
    fields = LINEINFO.unpack(buf)
    return fields[4], _cstr(fields[1])


def _queued_events(lfd):
    """Return the queued edge events as (timestamp ns, kind) without
    blocking."""
    events = []
    os.set_blocking(lfd, False)
    try:
        while True:
            try:
                data = os.read(lfd, EVENT.size * 16)
            except BlockingIOError:
                break
            if not data:
                break
            for pos in range(0, len(data) - EVENT.size + 1, EVENT.size):
                events.append(EVENT.unpack_from(data, pos)[0:2])
    finally:
        os.set_blocking(lfd, True)
    return events


def _pending_events(lfd):
    """Return the number of queued edge events without blocking."""
    return len(_queued_events(lfd))


def cmd_detect(_args):
    chips = []
    for entry in os.listdir("/dev"):
        if entry.startswith("gpiochip") and entry[8:].isdigit():
            chips.append(entry)
    status = 0
    for chip in sorted(chips, key=lambda c: int(c[8:])):
        try:
            fd = _open_chip(chip)
            try:
                name, label, lines = chip_info(fd, chip)
            finally:
                os.close(fd)
        except GpioError as exc:
            _report(exc)
            status = 1
            continue
        print("%s [%s] (%d lines)" % (name, label, lines))
    return status


def cmd_info(args):
    fd = _open_chip(args.chip)
    try:
        if args.offset is not None:
            print("line %d: %s" % (args.offset, line_info(fd, args.chip, args.offset)))
            return 0
        lines = chip_info(fd, args.chip)[2]
        for offset in range(lines):
            print("line %d: %s" % (offset, line_info(fd, args.chip, offset)))
    finally:
        os.close(fd)
    return 0


BIAS_FLAGS = {
    "pull-up": FLAG_BIAS_PULL_UP,
    "pull-down": FLAG_BIAS_PULL_DOWN,
    "disabled": FLAG_BIAS_DISABLED,
}


def cmd_get(args):
    flags = FLAG_INPUT | (FLAG_ACTIVE_LOW if args.active_low else 0)
    if args.bias:
        flags |= BIAS_FLAGS[args.bias]
    lfd = request_line(args.chip, args.offset, flags)
    try:
        buf = bytearray(VALUES.pack(0, 1))
        _ioctl(lfd, GET_VALUES, buf, "read of %s:%d" % (args.chip, args.offset))
        print(VALUES.unpack(buf)[0] & 1)
    finally:
        os.close(lfd)
    return 0


def cmd_set(args):
    flags = FLAG_OUTPUT | (FLAG_ACTIVE_LOW if args.active_low else 0)
    lfd = request_line(args.chip, args.offset, flags, args.value)
    print("holding %s:%d at %d" % (args.chip, args.offset, args.value), flush=True)
    try:
        while True:
            signal.pause()
    finally:
        os.close(lfd)


def cmd_hold(args):
    lfd = request_line(args.chip, args.offset, FLAG_INPUT)
    print("holding %s:%d as input" % (args.chip, args.offset), flush=True)
    try:
        while True:
            signal.pause()
    finally:
        os.close(lfd)


def cmd_mon(args):
    flags = FLAG_INPUT | FLAG_EDGE_RISING | FLAG_EDGE_FALLING
    lfd = request_line(args.chip, args.offset, flags)
    try:
        seen = 0
        while seen < args.events:
            data = os.read(lfd, EVENT.size * 16)
            for pos in range(0, len(data) - EVENT.size + 1, EVENT.size):
                ts, kind, offset, seqno, _line_seqno, *_pad = EVENT.unpack_from(data, pos)
                edge = {EVENT_RISING: "rising", EVENT_FALLING: "falling"}.get(kind, "unknown")
                print("%d %s offset=%d seqno=%d" % (ts, edge, offset, seqno), flush=True)
                seen += 1
                if seen >= args.events:
                    break
    finally:
        os.close(lfd)
    return 0


def cmd_edgeprobe(args):
    """Print "<offset> ok" or "<offset> <errno>" per line, stopping after
    --max accepted lines. A line whose interrupt a driver already requested
    is refused with EBUSY."""
    accepted = 0
    fd = _open_chip(args.chip)
    try:
        for offset in args.offsets:
            if args.max and accepted >= args.max:
                break
            try:
                lfd = request_line(args.chip, offset, FLAG_INPUT | EDGE_FLAGS, chip_fd=fd)
                os.close(lfd)
                print("%d ok" % offset, flush=True)
                accepted += 1
            except GpioError as exc:
                print("%d %s" % (offset, errno.errorcode.get(exc.err, str(exc.err))), flush=True)
    finally:
        os.close(fd)
    return 0


DT_ROOT = "/sys/firmware/devicetree/base"


def _dt_read(path):
    try:
        with open(path, "rb") as handle:
            return handle.read()
    except OSError:
        return None


def _dt_cells(raw):
    return list(struct.unpack(">%dI" % (len(raw) // 4), raw[: len(raw) // 4 * 4])) if raw else []


def _dt_enabled(path):
    status = _dt_read(os.path.join(path, "status"))
    return status is None or status.rstrip(b"\0") in (b"okay", b"ok")


def _gpio_ref_prop(prop):
    """Return True for a GPIO consumer property. gpiolib looks a consumer
    function up as <function>-gpios or <function>-gpio, and the unnamed
    function as gpios or gpio (gpio_suffixes in drivers/gpio/gpiolib.c), so
    regulator-fixed "gpio" and legacy "*-gpio" properties connect a line as
    much as "*-gpios" does."""
    return prop in ("gpios", "gpio") or prop.endswith(("-gpios", "-gpio"))


def cmd_dtrefs(args):
    """Print, one per line, "<offset> <reason>" for the lines of the GPIO
    controller at DT node NODE that the board DT configures, connects, hogs
    or names:
    - pins named in pin configuration states below NODE;
    - gpio-hog child nodes of NODE;
    - non-empty gpio-line-names entries of NODE;
    - lines referenced by gpio, gpios, *-gpio, *-gpios, interrupts-extended
      or interrupts of enabled nodes.
    --first is the number of the first line in DT, 1 for PMIC GPIO blocks
    (pinctrl-spmi-gpio), 0 otherwise. Line names are indexed by offset. Such
    a line is connected to something on the board even when no driver
    currently requests it."""
    node = os.path.realpath(args.node)
    found = {}

    def add(offset, why):
        if offset >= 0 and offset not in found:
            found[offset] = why

    own_cells = _dt_cells(_dt_read(os.path.join(node, "#gpio-cells")))
    own_ncells = own_cells[0] if own_cells else 2
    for dirpath, _dirs, files in os.walk(node):
        rel_state = os.path.relpath(dirpath, node)
        for prop in ("pins", "groups"):
            if prop in files:
                for name in (_dt_read(os.path.join(dirpath, prop)) or b"").split(b"\0"):
                    name = name.decode("ascii", "replace")
                    if name.startswith("gpio") and name[4:].isdigit():
                        add(int(name[4:]) - args.first, "pin state %s" % rel_state)
        if dirpath != node and "gpio-hog" in files and "gpios" in files:
            cells = _dt_cells(_dt_read(os.path.join(dirpath, "gpios")))
            for i in range(0, len(cells), max(own_ncells, 1)):
                add(cells[i] - args.first, "gpio-hog %s" % rel_state)
    names = (_dt_read(os.path.join(node, "gpio-line-names")) or b"").split(b"\0")
    for offset, name in enumerate(names):
        name = name.decode("utf-8", "replace").strip()
        if name:
            add(offset, "line name %s" % name)
    phandles = {}
    nodes = []
    for dirpath, _dirs, files in os.walk(DT_ROOT):
        nodes.append((dirpath, files))
        if "phandle" in files:
            cells = _dt_cells(_dt_read(os.path.join(dirpath, "phandle")))
            if cells:
                phandles[cells[0]] = dirpath
    own = [k for k, v in phandles.items() if os.path.realpath(v) == node]

    def ncells(ph, prop):
        cells = _dt_cells(_dt_read(os.path.join(phandles.get(ph, ""), prop)))
        return cells[0] if cells else 2

    def enabled(path):
        while path.startswith(DT_ROOT) and path != DT_ROOT:
            if not _dt_enabled(path):
                return False
            path = os.path.dirname(path)
        return True

    def irq_parent(path):
        while path.startswith(DT_ROOT):
            cells = _dt_cells(_dt_read(os.path.join(path, "interrupt-parent")))
            if cells:
                return cells[0]
            path = os.path.dirname(path)
        return None

    for dirpath, files in nodes:
        real = os.path.realpath(dirpath)
        if real == node or real.startswith(node + os.sep) or not enabled(dirpath):
            continue
        rel = os.path.relpath(dirpath, DT_ROOT)
        for prop in files:
            if _gpio_ref_prop(prop) or prop == "interrupts-extended":
                cells_prop = "#interrupt-cells" if prop == "interrupts-extended" else "#gpio-cells"
                cells = _dt_cells(_dt_read(os.path.join(dirpath, prop)))
                i = 0
                while i < len(cells):
                    ph = cells[i]
                    n = ncells(ph, cells_prop)
                    if ph in own and i + 1 < len(cells):
                        add(cells[i + 1] - args.first, "%s of /%s" % (prop, rel))
                    i += 1 + n
        if "interrupts" in files and irq_parent(dirpath) in own:
            n = ncells(own[0], "#interrupt-cells")
            cells = _dt_cells(_dt_read(os.path.join(dirpath, "interrupts")))
            for i in range(0, len(cells), max(n, 1)):
                add(cells[i] - args.first, "interrupts of /%s" % rel)
    for offset in sorted(found):
        print("%d %s" % (offset, found[offset].replace(" ", "_")))
    return 0


def _cycle_line(chip_fd, chip, offset, level, bias, drive):
    """One request, reconfigure and release cycle of an unused line resting
    at level. Every step keeps that level: active-low and edge detection only
    change how it is reported, bias requests repeat the bias that holds it,
    and the output drives the same level. Returns None or a failure text."""
    what = "%s:%d" % (chip, offset)
    bflag = _bias_flag(bias)
    lfd = request_line(chip, offset, FLAG_INPUT, chip_fd=chip_fd)
    try:
        flags, consumer = _consumer_of(chip_fd, chip, offset)
        if not flags & FLAG_USED or consumer != CONSUMER.decode():
            return "held line reports used=%d consumer=%s" % (1 if flags & FLAG_USED else 0, consumer or "-")
        steps = [("input", FLAG_INPUT, None, level)]
        if bflag:
            steps.append(("input %s" % bias, FLAG_INPUT | bflag, None, level))
        steps.append(("input active-low", FLAG_INPUT | bflag | FLAG_ACTIVE_LOW, None, 1 - level))
        steps.append(("input both-edges", FLAG_INPUT | bflag | EDGE_FLAGS, None, level))
        if drive:
            steps.append(("output %d" % level, FLAG_OUTPUT | bflag, level, level))
        steps.append(("input %s" % (bias if bflag else "unchanged-bias"), FLAG_INPUT | bflag, None, level))
        for index, (name, sflags, out, expect) in enumerate(steps):
            t_config = _now_ns()
            if index:
                set_config(lfd, sflags, out, what)
            got = get_value(lfd, what)
            if got != expect:
                return "%s read %d, expected %d" % (name, got, expect)
            if sflags & FLAG_OUTPUT:
                set_value(lfd, level, what)
                got = get_value(lfd, what)
                if got != level:
                    return "output after a write of %d read %d" % (level, got)
                if not _consumer_of(chip_fd, chip, offset)[0] & FLAG_OUTPUT:
                    return "line info does not report the output direction"
            if sflags & EDGE_FLAGS:
                events = _queued_events(lfd)
                if events:
                    ts, kind = events[0]
                    edge = {EVENT_RISING: "rising", EVENT_FALLING: "falling"}.get(kind, "unknown")
                    return ("edge detection on a line resting at %d queued %d events, the first %s "
                            "%.1f us after the edge request was made, now reads %d") % (
                                level, len(events), edge, (ts - t_config) / 1000.0, get_value(lfd, what))
    finally:
        os.close(lfd)
    if _consumer_of(chip_fd, chip, offset)[0] & FLAG_USED:
        return "line still reported used after release"
    return None


def cmd_cycle(args):
    chips = {}
    fds_before = _fd_count()
    _wait_go(args.go)
    print("start %d" % _now_ns(), flush=True)
    try:
        for chip, _offset, _level, _bias in args.lines:
            if chip not in chips:
                chips[chip] = _open_chip(chip)
        for cycle in range(1, args.cycles + 1):
            for chip, offset, level, bias in args.lines:
                try:
                    failure = _cycle_line(chips[chip], chip, offset, level, bias, args.drive_output)
                except GpioError as exc:
                    failure = "%s failed: %s (%s)" % (exc.what, os.strerror(exc.err),
                                                       errno.errorcode.get(exc.err, str(exc.err)))
                if failure:
                    print("cycle %d %s:%d FAIL %s" % (cycle, chip, offset, failure), flush=True)
                    return 1
            print("cycle %d ok" % cycle, flush=True)
    finally:
        for fd in chips.values():
            os.close(fd)
        print("end %d" % _now_ns(), flush=True)
        print("fds %d %d" % (fds_before, _fd_count()), flush=True)
    return 0


def cmd_race(args):
    _wait_go(args.go)
    start = _now_ns()
    try:
        lfd = request_line(args.chip, args.offset, FLAG_INPUT)
    except GpioError as exc:
        print("lost %s at %d" % (errno.errorcode.get(exc.err, str(exc.err)), start), flush=True)
        return 3 if exc.err == errno.EBUSY else 1
    print("won at %d" % start, flush=True)
    time.sleep(args.hold_ms / 1000.0)
    os.close(lfd)
    print("released at %d" % _now_ns(), flush=True)
    return 0


def cmd_watch(args):
    """Hold edge detection on a line. Without --toggles, count the events of
    a line that rests at its pull for --seconds or until the --stop file
    exists. With --toggles, flip the pull of an
    unconnected line and time each edge event from the bias change."""
    flags = FLAG_INPUT | EDGE_FLAGS | _bias_flag(args.bias)
    lfd = request_line(args.chip, args.offset, flags)
    what = "%s:%d" % (args.chip, args.offset)
    try:
        _wait_go(args.go)
        print("start %d" % _now_ns(), flush=True)
        if not args.toggles:
            deadline = time.monotonic() + args.seconds
            while time.monotonic() < deadline and not (args.stop and os.path.exists(args.stop)):
                time.sleep(0.05)
            print("events %d" % _pending_events(lfd), flush=True)
            print("end %d" % _now_ns(), flush=True)
            return 0
        other = "pull-down" if args.bias == "pull-up" else "pull-up"
        latencies = []
        wrong = 0
        for toggle in range(args.toggles):
            bias = other if toggle % 2 == 0 else args.bias
            want = EVENT_FALLING if bias == "pull-down" else EVENT_RISING
            t0 = _now_ns()
            set_config(lfd, FLAG_INPUT | EDGE_FLAGS | _bias_flag(bias), None, what)
            if not select.select([lfd], [], [], 1.0)[0]:
                print("toggle %d to %s: no edge event within 1 s" % (toggle + 1, bias), flush=True)
                wrong += 1
                continue
            data = os.read(lfd, EVENT.size)
            ts, kind = EVENT.unpack_from(data, 0)[0:2]
            if kind != want:
                wrong += 1
            latencies.append((ts - t0) / 1000.0)
            time.sleep(0.01)
        set_config(lfd, FLAG_INPUT | _bias_flag(args.bias), None, what)
        extra = _pending_events(lfd)
        print("toggles %d events %d wrong %d extra %d" % (args.toggles, len(latencies), wrong, extra), flush=True)
        if latencies:
            print(_stats_line("edge_event", latencies), flush=True)
        print("end %d" % _now_ns(), flush=True)
        return 0 if not wrong and not extra and len(latencies) == args.toggles else 1
    finally:
        os.close(lfd)


def _stats_line(name, samples):
    ordered = sorted(samples)
    n = len(ordered)
    mid = n // 2
    median = ordered[mid] if n % 2 else (ordered[mid - 1] + ordered[mid]) / 2.0
    return "kpi %s samples=%d median_us=%.1f min_us=%.1f max_us=%.1f" % (
        name, n, median, ordered[0], ordered[-1])


def cmd_kpi(args):
    """Time the GPIO v2 ioctls of one unused line resting at --level. Samples
    are wall-clock microseconds around each system call from this process,
    so they include the Python call overhead, reported as ioctl_floor."""
    level = args.level
    bflag = _bias_flag(args.bias)
    what = "%s:%d" % (args.chip, args.offset)
    names = ["ioctl_floor", "request", "get", "reconfigure", "release"]
    if args.drive_output:
        names[3:3] = ["output_request", "set"]
    samples = {name: [] for name in names}
    fd = _open_chip(args.chip)
    try:
        for index in range(args.warmup + args.samples):
            keep = index >= args.warmup
            buf = bytearray(CHIPINFO.size)
            t0 = _now_ns()
            _ioctl(fd, GET_CHIPINFO, buf, "chip info of %s" % args.chip)
            t1 = _now_ns()
            lfd = request_line(args.chip, args.offset, FLAG_INPUT | bflag, chip_fd=fd)
            t2 = _now_ns()
            got = get_value(lfd, what)
            t3 = _now_ns()
            if got != level:
                os.close(lfd)
                print("sample %d: input read %d, expected %d" % (index + 1, got, level), flush=True)
                return 1
            set_config(lfd, FLAG_INPUT | bflag | FLAG_ACTIVE_LOW, None, what)
            t4 = _now_ns()
            os.close(lfd)
            t5 = _now_ns()
            if keep:
                samples["ioctl_floor"].append((t1 - t0) / 1000.0)
                samples["request"].append((t2 - t1) / 1000.0)
                samples["get"].append((t3 - t2) / 1000.0)
                samples["reconfigure"].append((t4 - t3) / 1000.0)
                samples["release"].append((t5 - t4) / 1000.0)
            if args.drive_output:
                t0 = _now_ns()
                lfd = request_line(args.chip, args.offset, FLAG_OUTPUT | bflag, level, chip_fd=fd)
                t1 = _now_ns()
                set_value(lfd, level, what)
                t2 = _now_ns()
                got = get_value(lfd, what)
                set_config(lfd, FLAG_INPUT | bflag, None, what)
                os.close(lfd)
                if got != level:
                    print("sample %d: output read %d, expected %d" % (index + 1, got, level), flush=True)
                    return 1
                if keep:
                    samples["output_request"].append((t1 - t0) / 1000.0)
                    samples["set"].append((t2 - t1) / 1000.0)
    finally:
        os.close(fd)
    if args.raw:
        with open(args.raw, "w") as raw:
            for name in names:
                raw.write("%s %s\n" % (name, " ".join("%.1f" % v for v in samples[name])))
    for name in names:
        print(_stats_line(name, samples[name]), flush=True)
    return 0


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = parser.add_subparsers(dest="cmd", required=True)
    sub.add_parser("probe")
    sub.add_parser("detect")
    p = sub.add_parser("info")
    p.add_argument("chip")
    p.add_argument("offset", nargs="?", type=int)
    p = sub.add_parser("get")
    p.add_argument("chip")
    p.add_argument("offset", type=int)
    p.add_argument("-l", "--active-low", action="store_true")
    p.add_argument("-b", "--bias", choices=sorted(BIAS_FLAGS))
    p = sub.add_parser("set")
    p.add_argument("chip")
    p.add_argument("offset", type=int)
    p.add_argument("value", type=int, choices=(0, 1))
    p.add_argument("-l", "--active-low", action="store_true")
    p = sub.add_parser("hold")
    p.add_argument("chip")
    p.add_argument("offset", type=int)
    p = sub.add_parser("mon")
    p.add_argument("chip")
    p.add_argument("offset", type=int)
    p.add_argument("-n", "--events", type=int, default=1)
    p = sub.add_parser("edgeprobe")
    p.add_argument("chip")
    p.add_argument("offsets", type=int, nargs="+")
    p.add_argument("--max", type=int, default=0)
    p = sub.add_parser("dtrefs")
    p.add_argument("node")
    p.add_argument("--first", type=int, default=0)
    p = sub.add_parser("cycle", help="request, reconfigure (input, bias, active-low, "
                       "edge detection, output at the resting level) and release lines")
    p.add_argument("lines", type=_parse_line, nargs="+")
    p.add_argument("-n", "--cycles", type=int, default=1)
    p.add_argument("--drive-output", action="store_true")
    p.add_argument("--go", help="start when this file exists")
    p = sub.add_parser("race")
    p.add_argument("chip")
    p.add_argument("offset", type=int)
    p.add_argument("--hold-ms", type=int, default=2000)
    p.add_argument("--go")
    p = sub.add_parser("watch")
    p.add_argument("chip")
    p.add_argument("offset", type=int)
    p.add_argument("--bias", choices=("pull-up", "pull-down", "-"), default="-")
    p.add_argument("--seconds", type=float, default=3.0)
    p.add_argument("--toggles", type=int, default=0,
                   help="flip the pull this many times, only for unconnected lines")
    p.add_argument("--go")
    p.add_argument("--stop", help="stop watching when this file exists")
    p = sub.add_parser("kpi")
    p.add_argument("chip")
    p.add_argument("offset", type=int)
    p.add_argument("--level", type=int, choices=(0, 1), required=True)
    p.add_argument("--bias", choices=("pull-up", "pull-down", "-"), default="-")
    p.add_argument("--drive-output", action="store_true")
    p.add_argument("-n", "--samples", type=int, default=100)
    p.add_argument("-w", "--warmup", type=int, default=10)
    p.add_argument("--raw")
    args = parser.parse_args()
    if getattr(args, "toggles", 0) and args.bias == "-":
        parser.error("watch --toggles needs --bias pull-up or pull-down")

    handlers = {
        "probe": lambda _a: 0,
        "detect": cmd_detect,
        "info": cmd_info,
        "get": cmd_get,
        "set": cmd_set,
        "hold": cmd_hold,
        "mon": cmd_mon,
        "edgeprobe": cmd_edgeprobe,
        "dtrefs": cmd_dtrefs,
        "cycle": cmd_cycle,
        "race": cmd_race,
        "watch": cmd_watch,
        "kpi": cmd_kpi,
    }
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    try:
        return handlers[args.cmd](args)
    except GpioError as exc:
        _report(exc)
        return 1
    except KeyboardInterrupt:
        return 1


if __name__ == "__main__":
    sys.exit(main())
