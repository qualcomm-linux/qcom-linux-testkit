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
  probe                           exit 0 when this client can run

Errors are printed to stderr with the errno name and exit with status 1.
"""

import argparse
import errno
import fcntl
import os
import signal
import struct
import sys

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


def request_line(chip, offset, flags, output_value=None):
    """Request one line and return the line file descriptor."""
    fd = _open_chip(chip)
    try:
        offsets = [offset] + [0] * (LINES_MAX - 1)
        attrs = [0] * (len(CONFIG_ATTR) * NUM_ATTRS_MAX)
        num_attrs = 0
        if output_value is not None:
            attrs[0:4] = [ATTR_ID_OUTPUT_VALUES, 0, output_value & 1, 1]
            num_attrs = 1
        buf = bytearray(
            REQUEST.pack(
                *offsets,
                CONSUMER,
                flags,
                num_attrs,
                0, 0, 0, 0, 0,
                *attrs,
                1,
                0,
                0, 0, 0, 0, 0,
                0,
            )
        )
        _ioctl(fd, GET_LINE, buf, "request of %s:%d" % (chip, offset))
        return struct.unpack_from("=i", buf, REQUEST.size - 4)[0]
    finally:
        os.close(fd)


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
    args = parser.parse_args()

    handlers = {
        "probe": lambda _a: 0,
        "detect": cmd_detect,
        "info": cmd_info,
        "get": cmd_get,
        "set": cmd_set,
        "hold": cmd_hold,
        "mon": cmd_mon,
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
