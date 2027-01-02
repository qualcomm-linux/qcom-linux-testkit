#!/usr/bin/env python3
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
"""V4L2 memory-to-memory codec session client for the session-limit suites.

  nodes [--dec-size WxH --enc-size WxH]
                                 list the codec nodes: "NODE path role=dec|enc
                                 driver=D card=C codecs=h264,hevc", the frame
                                 size range each node enumerates for each
                                 codec (ENUM_FRAMESIZES) with whether the
                                 requested size fits ("SIZE ... ok=1|0"), the
                                 profile and level menus of each encoder
                                 codec (QUERYCTRL, QUERYMENU, "PROFILE ..."
                                 and "LEVEL ...") and the frame rates the
                                 encoder offers at each size
                                 (ENUM_FRAMEINTERVALS, "FPS ...") and the
                                 rate a fresh encoder handle runs at
                                 (VIDIOC_G_PARM on CAPTURE, "PARM ...")
  openprobe --max N              open the codec nodes (open only, no format or
                                 buffers), alternating decoder and encoder,
                                 until the driver refuses or N are open, and
                                 report "OPENCAP status=refused|no_limit
                                 accepted=K stage=open errno=E"
  sessions --count N | --max N   [--start-index K] open sessions alternating a decoder of
                                 --dec-size and an encoder of --enc-size, each
                                 one opened, formatted (S_FMT), given buffers
                                 (REQBUFS) and started (STREAMON), and keep
                                 them all running. --max N tries up to N + 1
                                 sessions, so a limit of exactly N is found,
                                 stops at the first refusal and reports the
                                 limit; --count
                                 requires every session to be accepted. Then,
                                 with --over N extra attempts, each must be
                                 refused cleanly while the held sessions still
                                 stream, and every held session is stopped.
                                 --node PATH:ROLE (repeatable) names the codec
                                 nodes instead of enumerating them, needed
                                 while other sessions already hold the driver
                                 at its limit. --dec-codecs hevc,h264 sets the
                                 codecs the decoders alternate.
  yuv --out F --size WxH --frames N
                                 write a deterministic moving NV12 pattern

Every result is one "<TAG> key=value ..." line on stdout. The exit status is
0 when the command measured what it was asked, 1 on a failed check it decides
itself and 2 when it could not run. A refused step reports its stage (open,
S_FMT, REQBUFS or STREAMON) and errno name.
"""

import argparse
import errno
import fcntl
import glob
import os
import struct
import sys

IOC_NRBITS, IOC_TYPEBITS, IOC_SIZEBITS = 8, 8, 14
IOC_WRITE, IOC_READ = 1, 2


def ioc(direction, nr, size):
    return ((direction << (IOC_NRBITS + IOC_TYPEBITS + IOC_SIZEBITS)) |
            (size << (IOC_NRBITS + IOC_TYPEBITS)) | (ord("V") << IOC_NRBITS) | nr)


FMT_SIZE = 208 if struct.calcsize("P") == 8 else 204
VIDIOC_QUERYCAP = ioc(IOC_READ, 0, 104)
VIDIOC_ENUM_FMT = ioc(IOC_READ | IOC_WRITE, 2, 64)
VIDIOC_S_FMT = ioc(IOC_READ | IOC_WRITE, 5, FMT_SIZE)
VIDIOC_REQBUFS = ioc(IOC_READ | IOC_WRITE, 8, 20)
VIDIOC_STREAMON = ioc(IOC_WRITE, 18, 4)
VIDIOC_STREAMOFF = ioc(IOC_WRITE, 19, 4)
VIDIOC_QUERYCTRL = ioc(IOC_READ | IOC_WRITE, 36, 68)
VIDIOC_QUERYMENU = ioc(IOC_READ | IOC_WRITE, 37, 44)
VIDIOC_ENUM_FRAMESIZES = ioc(IOC_READ | IOC_WRITE, 74, 44)
VIDIOC_ENUM_FRAMEINTERVALS = ioc(IOC_READ | IOC_WRITE, 75, 52)
VIDIOC_G_PARM = ioc(IOC_READ | IOC_WRITE, 21, 204)
# Level menu control and the level of each menu index (v4l2-controls.h).
LEVEL_MENUS = {
    "h264": (0x00990900 + 359, ["1.0", "1B", "1.1", "1.2", "1.3", "2.0", "2.1", "2.2", "3.0",
                                "3.1", "3.2", "4.0", "4.1", "4.2", "5.0", "5.1", "5.2", "6.0",
                                "6.1", "6.2"]),
    "hevc": (0x00990900 + 616, ["1.0", "2.0", "2.1", "3.0", "3.1", "4.0", "4.1", "5.0", "5.1",
                                "5.2", "6.0", "6.1", "6.2"]),
}
# Profile menu control and the profile of each menu index (v4l2-controls.h).
PROFILE_MENUS = {
    "h264": (0x00990900 + 363, ["baseline", "constrained_baseline", "main", "extended", "high",
                                "high_10", "high_422", "high_444_predictive", "high_10_intra",
                                "high_422_intra", "high_444_intra", "cavlc_444_intra",
                                "scalable_baseline", "scalable_high", "scalable_high_intra",
                                "stereo_high", "multiview_high", "constrained_high"]),
    "hevc": (0x00990900 + 615, ["main", "main_still_picture", "main_10"]),
}

CAP_M2M_MPLANE = 0x00004000
CAP_DEVICE_CAPS = 0x80000000
OUTPUT_MP, CAPTURE_MP = 10, 9


def fourcc(text):
    return struct.unpack("<I", text.encode("ascii"))[0]


CODECS = {"h264": fourcc("H264"), "hevc": fourcc("HEVC")}
NV12 = fourcc("NV12")
ENCODER_CODECS = {"h264", "hevc"}


def errname(err):
    return errno.errorcode.get(err, str(err))


def parse_size(text):
    width, height = text.lower().split("x")
    return int(width), int(height)


def ioctl(fd, request, buf):
    try:
        fcntl.ioctl(fd, request, buf, True)
        return 0
    except OSError as exc:
        return exc.errno or errno.EIO


def querycap(path):
    try:
        fd = os.open(path, os.O_RDWR | os.O_NONBLOCK)
    except OSError:
        return None
    try:
        buf = bytearray(104)
        if ioctl(fd, VIDIOC_QUERYCAP, buf):
            return None
        driver = bytes(buf[0:16]).split(b"\0")[0].decode("ascii", "replace")
        card = bytes(buf[16:48]).split(b"\0")[0].decode("ascii", "replace")
        caps = struct.unpack_from("<I", buf, 84)[0]
        device_caps = struct.unpack_from("<I", buf, 88)[0]
        if caps & CAP_DEVICE_CAPS:
            caps = device_caps
        if not caps & CAP_M2M_MPLANE:
            return None
        # A codec has a compressed format on one queue: the role follows
        # which queue lists H.264 or HEVC.
        role = None
        codecs = []
        for qtype, name in ((OUTPUT_MP, "dec"), (CAPTURE_MP, "enc")):
            index = 0
            while index < 64:
                fmt = bytearray(64)
                struct.pack_into("<II", fmt, 0, index, qtype)
                if ioctl(fd, VIDIOC_ENUM_FMT, fmt):
                    break
                pix = struct.unpack_from("<I", fmt, 44)[0]
                for codec, code in sorted(CODECS.items()):
                    if pix == code:
                        role = name
                        if codec not in codecs:
                            codecs.append(codec)
                index += 1
        return driver, card, role, codecs
    finally:
        os.close(fd)


def find_nodes():
    found = []
    for path in sorted(glob.glob("/dev/video*"), key=lambda p: int("0" + "".join(
            c for c in p if c.isdigit()))):
        info = querycap(path)
        if info and info[2]:
            found.append((path, info[2], info[0], info[1], info[3]))
    return found


def frame_sizes(path, codec):
    """ENUM_FRAMESIZES of <codec> on <path>: ("discrete", [(w, h), ...]) or
    (kind, (min_w, max_w, step_w, min_h, max_h, step_h)), or (None, errno
    name) when the node does not enumerate sizes."""
    try:
        fd = os.open(path, os.O_RDWR | os.O_NONBLOCK)
    except OSError as exc:
        return None, errname(exc.errno or errno.EIO)
    try:
        sizes = []
        for index in range(64):
            buf = bytearray(44)
            struct.pack_into("<II", buf, 0, index, CODECS[codec])
            err = ioctl(fd, VIDIOC_ENUM_FRAMESIZES, buf)
            if err:
                if index == 0:
                    return None, errname(err)
                break
            kind = struct.unpack_from("<I", buf, 8)[0]
            vals = struct.unpack_from("<6I", buf, 12)
            if kind != 1:
                return ("continuous" if kind == 2 else "stepwise"), vals
            sizes.append((vals[0], vals[1]))
        return "discrete", sizes
    finally:
        os.close(fd)


def size_fits(kind, vals, width, height):
    if kind is None:
        return True
    if kind == "discrete":
        return (width, height) in vals
    min_w, max_w, step_w, min_h, max_h, step_h = vals
    if not (min_w <= width <= max_w and min_h <= height <= max_h):
        return False
    if kind == "stepwise" and step_w and step_h:
        return (width - min_w) % step_w == 0 and (height - min_h) % step_h == 0
    return True


def size_text(kind, vals):
    if kind is None:
        return "not-enumerated(%s)" % vals
    if kind == "discrete":
        return "discrete:" + ",".join("%dx%d" % v for v in vals)
    return "%s:%dx%d-%dx%d,step=%dx%d" % (kind, vals[0], vals[3], vals[1], vals[4], vals[2], vals[5])


def codec_levels(path, codec):
    """Menu entries of the level control of <codec> on an encoder, as level
    names ("5.0"), or None when the control is not registered."""
    return menu_entries(path, *LEVEL_MENUS[codec])


def codec_profiles(path, codec):
    """Menu entries of the profile control of <codec> on an encoder, as
    profile names ("high"), or None when the control is not registered."""
    return menu_entries(path, *PROFILE_MENUS[codec])


def driver_rate(path):
    """Frame rate a fresh encoder handle runs at: VIDIOC_G_PARM on the
    CAPTURE queue, the rate the encoder's rate control uses. Returns
    (fps, None) or (None, errno)."""
    try:
        fd = os.open(path, os.O_RDWR | os.O_NONBLOCK)
    except OSError as exc:
        return None, exc.errno
    try:
        buf = bytearray(204)
        struct.pack_into("<I", buf, 0, CAPTURE_MP)
        err = ioctl(fd, VIDIOC_G_PARM, buf)
        if err:
            return None, err
        num, den = struct.unpack_from("<II", buf, 12)
        if not num or not den:
            return None, errno.EINVAL
        return round(den / num), None
    finally:
        os.close(fd)


def frame_rates(path, pixfmt, width, height):
    """ENUM_FRAMEINTERVALS of <pixfmt> at <width>x<height> on <path>, as the
    offered frame rates: ("range", (min_fps, max_fps)) for a continuous or
    stepwise interval, ("discrete", [fps, ...]), or (None, errno name) when
    the node does not enumerate intervals. Rates are whole frames per
    second, rounded down at the top and up at the bottom of a range."""
    try:
        fd = os.open(path, os.O_RDWR | os.O_NONBLOCK)
    except OSError as exc:
        return None, errname(exc.errno or errno.EIO)
    try:
        rates = []
        for index in range(32):
            buf = bytearray(52)
            struct.pack_into("<IIII", buf, 0, index, pixfmt, width, height)
            err = ioctl(fd, VIDIOC_ENUM_FRAMEINTERVALS, buf)
            if err:
                if index == 0:
                    return None, errname(err)
                break
            kind = struct.unpack_from("<I", buf, 16)[0]
            vals = struct.unpack_from("<6I", buf, 20)
            if kind != 1:
                # min/max are intervals (seconds per frame): the shortest
                # interval is the highest rate.
                (n_min, d_min, n_max, d_max) = vals[:4]
                if not (n_min and d_min and n_max and d_max):
                    return None, "EINVAL"
                return "range", (-(-d_max // n_max), d_min // n_min)
            if vals[0]:
                rates.append(vals[1] // vals[0])
        return "discrete", rates
    finally:
        os.close(fd)


def rate_text(kind, vals):
    if kind is None:
        return "not-enumerated(%s)" % vals
    if kind == "discrete":
        return "discrete:" + ",".join(str(v) for v in vals)
    return "range:%d-%d" % vals


def menu_entries(path, cid, names):
    """Names of the menu entries <path> offers for control <cid>, or None
    when the control is not registered."""
    try:
        fd = os.open(path, os.O_RDWR | os.O_NONBLOCK)
    except OSError:
        return None
    try:
        buf = bytearray(68)
        struct.pack_into("<I", buf, 0, cid)
        if ioctl(fd, VIDIOC_QUERYCTRL, buf):
            return None
        low, high = struct.unpack_from("<ii", buf, 40)
        entries = []
        for index in range(max(low, 0), min(high, len(names) - 1) + 1):
            menu = bytearray(44)
            struct.pack_into("<II", menu, 0, cid, index)
            if not ioctl(fd, VIDIOC_QUERYMENU, menu):
                entries.append(names[index])
        return entries
    finally:
        os.close(fd)


class Refusal(Exception):
    def __init__(self, stage, err):
        super().__init__("%s:%s" % (stage, errname(err)))
        self.stage = stage
        self.err = err


def set_fmt(fd, qtype, pixfmt, width, height):
    buf = bytearray(FMT_SIZE)
    struct.pack_into("<I", buf, 0, qtype)
    off = 8 if FMT_SIZE == 208 else 4
    struct.pack_into("<IIII", buf, off, width, height, pixfmt, 0)
    return ioctl(fd, VIDIOC_S_FMT, buf), buf


def reqbufs(fd, qtype, count):
    buf = bytearray(20)
    struct.pack_into("<III", buf, 0, count, qtype, 1)
    return ioctl(fd, VIDIOC_REQBUFS, buf), struct.unpack_from("<I", buf, 0)[0]


def streamon(fd, qtype, on=True):
    buf = bytearray(struct.pack("<i", qtype))
    return ioctl(fd, VIDIOC_STREAMON if on else VIDIOC_STREAMOFF, buf)


class Session:
    def __init__(self, index, node, role, codec, size):
        self.index, self.node, self.role = index, node, role
        self.codec, self.size = codec, size
        self.fd = -1
        self.queues = []

    def start(self):
        width, height = self.size
        try:
            self.fd = os.open(self.node, os.O_RDWR | os.O_NONBLOCK)
        except OSError as exc:
            raise Refusal("open", exc.errno or errno.EIO)
        raw, comp = NV12, CODECS[self.codec]
        if self.role == "dec":
            plan = [(OUTPUT_MP, comp), (CAPTURE_MP, raw)]
        else:
            plan = [(OUTPUT_MP, raw), (CAPTURE_MP, comp)]
        for qtype, pix in plan:
            err, _ = set_fmt(self.fd, qtype, pix, width, height)
            if err:
                raise Refusal("S_FMT", err)
        for qtype, _ in plan:
            err, got = reqbufs(self.fd, qtype, 4)
            if err:
                raise Refusal("REQBUFS", err)
            if got == 0:
                raise Refusal("REQBUFS", errno.ENOMEM)
        # A decoder starts its capture queue only after the stream header
        # reported the format, its bitstream queue alone is a started session.
        start = [OUTPUT_MP] if self.role == "dec" else [OUTPUT_MP, CAPTURE_MP]
        for qtype in start:
            err = streamon(self.fd, qtype)
            if err:
                raise Refusal("STREAMON", err)
            self.queues.append(qtype)

    def still_running(self):
        """A held session still accepts STREAMON on its started queue (the
        queue is already streaming, so the driver must answer success)."""
        return all(streamon(self.fd, q) == 0 for q in self.queues)

    def stop(self):
        status = 0
        for qtype in reversed(self.queues):
            err = streamon(self.fd, qtype, on=False)
            status = status or err
        self.queues = []
        if self.fd >= 0:
            os.close(self.fd)
            self.fd = -1
        return status


def fd_count():
    try:
        return len(os.listdir("/proc/self/fd"))
    except OSError:
        return -1


def plan_session(index, nodes, args):
    """Even indexes decode, odd ones encode, falling back to the role that
    exists; decoders alternate the --dec-codecs (default HEVC, then AVC)."""
    decs = [n for n in nodes if n[1] == "dec"]
    encs = [n for n in nodes if n[1] == "enc"]
    want_dec = index % 2 == 0
    if want_dec and not decs:
        want_dec = False
    if not want_dec and not encs:
        want_dec = True
    if want_dec:
        dec_codecs = [c for c in args.dec_codecs.split(",") if c] or ["hevc", "h264"]
        codec = dec_codecs[(index // 2) % len(dec_codecs)]
        return decs[0][0], "dec", codec, parse_size(args.dec_size)
    return encs[0][0], "enc", "h264", parse_size(args.enc_size)


def cmd_nodes(args):
    nodes = find_nodes()
    for path, role, driver, card, codecs in nodes:
        print("NODE %s role=%s driver=%s card=%s codecs=%s" % (
            path, role, driver, card.replace(" ", "_"), ",".join(codecs) or "none"))
    for path, role, _, _, codecs in nodes:
        want = args.dec_size if role == "dec" else args.enc_size
        for codec in codecs:
            kind, vals = frame_sizes(path, codec)
            # The encoders also produce the decoder reference streams, so an
            # encoder must offer the decoder size as well.
            sizes = [want] if role == "dec" else sorted({args.enc_size, args.dec_size})
            for size in sizes:
                width, height = parse_size(size)
                print("SIZE node=%s role=%s codec=%s want=%s offered=%s ok=%d" % (
                    path, role, codec, size, size_text(kind, vals),
                    1 if size_fits(kind, vals, width, height) else 0))
        if role == "enc":
            for codec in codecs:
                levels = codec_levels(path, codec)
                print("LEVEL node=%s codec=%s levels=%s" % (
                    path, codec, ",".join(levels) if levels is not None else "not-registered"))
                profiles = codec_profiles(path, codec)
                print("PROFILE node=%s codec=%s profiles=%s" % (
                    path, codec, ",".join(profiles) if profiles is not None else "not-registered"))
            for size in sorted({args.enc_size, args.dec_size}):
                width, height = parse_size(size)
                kind, vals = frame_rates(path, NV12, width, height)
                print("FPS node=%s size=%s pixfmt=NV12 offered=%s" % (
                    path, size, rate_text(kind, vals)))
            rate, err = driver_rate(path)
            print("PARM node=%s frame_rate=%s" % (
                path, rate if rate else "not-reported(%s)" % errname(err)))
    print("NODES count=%d dec=%d enc=%d" % (
        len(nodes), sum(1 for n in nodes if n[1] == "dec"),
        sum(1 for n in nodes if n[1] == "enc")))
    return 0 if nodes else 2


def cmd_openprobe(args):
    """Open the codec nodes alone (no S_FMT, no buffers), alternating the
    decoder and the encoder like the mixed workload, until the driver
    refuses an open or --max are open: the instance cap of the driver
    (iris_add_session() refuses the open beyond max_session_count times the
    core count) independent of the resources a session holds."""
    nodes = given_nodes(args.node) if args.node else find_nodes()
    if not nodes:
        print("OPENCAP status=nonodes accepted=0")
        return 2
    held, refusal = [], None
    for index in range(args.max + 1):
        node = plan_session(index, nodes, args)[0]
        try:
            held.append(os.open(node, os.O_RDWR | os.O_NONBLOCK))
        except OSError as exc:
            refusal = (node, exc.errno or errno.EIO)
            break
    count = len(held)
    for fd in held:
        os.close(fd)
    if refusal is None:
        print("OPENCAP status=no_limit accepted=%d bound=%d" % (count, args.max))
        return 0
    print("OPENCAP status=refused accepted=%d node=%s stage=open errno=%s bound=%d" % (
        count, refusal[0], errname(refusal[1]), args.max))
    return 0


def given_nodes(specs):
    """Nodes named with --node PATH:ROLE. Enumerating them opens every node,
    which the driver refuses once its session limit is reached, so a probe
    started while sessions are held takes the nodes found beforehand."""
    nodes = []
    for spec in specs:
        path, _, role = spec.rpartition(":")
        if not path or role not in ("dec", "enc"):
            raise ValueError("--node needs PATH:dec or PATH:enc, got %r" % spec)
        nodes.append((path, role, "", "", []))
    return nodes


def cmd_sessions(args):
    nodes = given_nodes(args.node) if args.node else find_nodes()
    if not nodes:
        print("RESULT status=nonodes")
        return 2
    # --max N must be able to find a limit of exactly N, the driver session
    # cap (iris_add_session() refuses the open beyond max_session_count).
    limit = args.count if args.count else args.max + 1
    fds_before = fd_count()
    held, refusal, bad = [], None, 0
    for index in range(args.start_index, args.start_index + limit):
        node, role, codec, size = plan_session(index, nodes, args)
        session = Session(index, node, role, codec, size)
        try:
            session.start()
        except Refusal as exc:
            print("SESSION idx=%d node=%s role=%s codec=%s size=%dx%d state=refused stage=%s errno=%s" % (
                index, node, role, codec, size[0], size[1], exc.stage, errname(exc.err)))
            session.stop()
            refusal = exc
            break
        held.append(session)
        print("SESSION idx=%d node=%s role=%s codec=%s size=%dx%d state=running" % (
            index, node, role, codec, size[0], size[1]))
    count = len(held)
    if args.count and refusal is not None:
        print("RESULT status=refused_below_count accepted=%d wanted=%d stage=%s errno=%s" % (
            count, args.count, refusal.stage, errname(refusal.err)))
        for session in held:
            session.stop()
        return 1
    if args.max and refusal is None:
        print("RESULT status=no_limit accepted=%d cap=%d" % (count, args.max))
        for session in held:
            session.stop()
        return 2
    over_ok = 0
    for extra in range(args.over):
        index = args.start_index + count + extra
        node, role, codec, size = plan_session(index, nodes, args)
        session = Session(index, node, role, codec, size)
        try:
            session.start()
        except Refusal as exc:
            over_ok += 1
            print("OVER idx=%d node=%s role=%s state=refused stage=%s errno=%s" % (
                index, node, role, exc.stage, errname(exc.err)))
            session.stop()
            continue
        print("OVER idx=%d node=%s role=%s state=ACCEPTED" % (index, node, role))
        held.append(session)
        bad += 1
    for session in held:
        if not session.still_running():
            print("HELD idx=%d state=degraded" % session.index)
            bad += 1
    stop_bad = 0
    for session in held:
        if session.stop():
            stop_bad += 1
    fds_after = fd_count()
    leaked = fds_after - fds_before if fds_before >= 0 and fds_after >= 0 else 0
    print("RESULT status=%s accepted=%d over_refused=%d over=%d held_degraded_or_over_accepted=%d "
          "stop_errors=%d fd_before=%d fd_after=%d leaked=%d%s" % (
              "ok" if not bad and not stop_bad and not leaked else "fail", count, over_ok, args.over, bad,
              stop_bad, fds_before, fds_after, leaked,
              " stage=%s errno=%s" % (refusal.stage, errname(refusal.err)) if refusal else ""))
    return 0 if not bad and not stop_bad and not leaked else 1


def cmd_yuv(args):
    width, height = parse_size(args.size)
    luma, chroma = width * height, width * height // 2
    with open(args.out, "wb") as out:
        for frame in range(args.frames):
            rows = []
            for y in range(height):
                rows.append(ramp_row(width, (frame * 3 + y // 4) & 0xFF))
            out.write(b"".join(rows)[:luma])
            ramp = bytes((frame * 7 + i) & 0xFF for i in range(256))
            out.write((ramp * (chroma // 256 + 1))[:chroma])
    print("YUV out=%s frames=%d bytes=%d" % (args.out, args.frames, os.path.getsize(args.out)))
    return 0


def ramp_row(width, base):
    ramp = bytes((base + i // 2) & 0xFF for i in range(64))
    return (ramp * (width // 64 + 1))[:width]


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    sub = parser.add_subparsers(dest="cmd", required=True)
    nod = sub.add_parser("nodes")
    nod.add_argument("--dec-size", default="1920x1080")
    nod.add_argument("--enc-size", default="1280x720")
    opn = sub.add_parser("openprobe")
    opn.add_argument("--max", type=int, required=True)
    opn.add_argument("--node", action="append", default=[])
    opn.add_argument("--dec-codecs", default="hevc,h264")
    opn.add_argument("--dec-size", default="1920x1080")
    opn.add_argument("--enc-size", default="1280x720")
    ses = sub.add_parser("sessions")
    ses.add_argument("--count", type=int, default=0)
    ses.add_argument("--max", type=int, default=0)
    ses.add_argument("--over", type=int, default=0)
    ses.add_argument("--start-index", type=int, default=0)
    ses.add_argument("--node", action="append", default=[])
    ses.add_argument("--dec-size", default="1920x1080")
    ses.add_argument("--enc-size", default="1280x720")
    ses.add_argument("--dec-codecs", default="hevc,h264")
    yuv = sub.add_parser("yuv")
    yuv.add_argument("--out", required=True)
    yuv.add_argument("--size", required=True)
    yuv.add_argument("--frames", type=int, required=True)
    args = parser.parse_args()
    if args.cmd == "sessions" and bool(args.count) == bool(args.max):
        parser.error("sessions needs exactly one of --count and --max")
    try:
        return {"nodes": cmd_nodes, "openprobe": cmd_openprobe, "sessions": cmd_sessions,
                "yuv": cmd_yuv}[args.cmd](args)
    except (OSError, ValueError) as exc:
        print("ERROR %s" % exc, file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
