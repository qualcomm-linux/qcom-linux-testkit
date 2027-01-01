#!/usr/bin/env python3
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
"""Stateful V4L2 decoder format and colorimetry probe (multi-planar API).

Feeds the head of a bitstream to a decoder node, waits for the
V4L2_EVENT_SOURCE_CHANGE event, then prints key=value lines: the CAPTURE
formats the driver offers for that stream, the colorimetry of G_FMT and the
result of selecting each offered format with S_FMT. No frames are dequeued.
With "--sessions <node> <limit>" it instead prints how many instances of the
node can be open at once (bounded by <limit>).

usage: v4l2_dec_formats.py CODEC CLIP TIMEOUT [NODE] [READY-FILE RELEASE-FILE]

With READY-FILE and RELEASE-FILE the session is kept open after the formats
are printed: READY-FILE is created, then the client waits until RELEASE-FILE
exists (at most TIMEOUT seconds), so several clients can be made to hold
their decoder sessions at the same time.
"""
import ctypes
import errno
import fcntl
import glob
import mmap
import os
import select
import struct
import sys
import time

CAP, OUT = 9, 10
MEMMAP = 1
EV_SRC = 5
FOURCC = {"h264": "H264", "hevc": "HEVC", "vp9": "VP90", "av1": "AV01"}


def fcc(s):
    return struct.unpack("<I", s.encode())[0]


def name(v):
    return struct.pack("<I", v).decode("ascii", "replace")


def ioc(d, nr, size):
    return (d << 30) | (size << 16) | (ord("V") << 8) | nr


R, W = 2, 1
SZ_FMT, SZ_BUF, SZ_PLANE, SZ_EV = 208, 88, 64, 136
QUERYCAP = ioc(R, 0, 104)
ENUM_FMT = ioc(R | W, 2, 64)
G_FMT = ioc(R | W, 4, SZ_FMT)
S_FMT = ioc(R | W, 5, SZ_FMT)
REQBUFS = ioc(R | W, 8, 20)
QUERYBUF = ioc(R | W, 9, SZ_BUF)
QBUF = ioc(R | W, 15, SZ_BUF)
STREAMON = ioc(W, 18, 4)
STREAMOFF = ioc(W, 19, 4)
ENUM_FRAMESIZES = ioc(R | W, 74, 44)
DQEVENT = ioc(R, 89, SZ_EV)
SUBSCRIBE = ioc(W, 90, 32)


def call(fd, req, buf):
    b = ctypes.create_string_buffer(bytes(buf), len(buf))
    fcntl.ioctl(fd, req, b, True)
    return b.raw


def querycap(fd):
    raw = call(fd, QUERYCAP, bytes(104))
    drv = raw[:16].split(b"\0")[0].decode()
    card = raw[16:48].split(b"\0")[0].decode()
    caps = struct.unpack_from("<I", raw, 88)[0]
    return drv, card, caps


def enum_fmts(fd, typ):
    out = []
    i = 0
    while True:
        b = bytearray(64)
        struct.pack_into("<II", b, 0, i, typ)
        try:
            raw = call(fd, ENUM_FMT, b)
        except OSError:
            return out
        pf = struct.unpack_from("<I", raw, 44)[0]
        out.append(name(pf))
        i += 1


def min_framesize(fd, pf):
    """Smallest coded size VIDIOC_ENUM_FRAMESIZES reports for <pf>, or None."""
    b = bytearray(44)
    struct.pack_into("<II", b, 0, 0, pf)
    try:
        raw = call(fd, ENUM_FRAMESIZES, b)
    except OSError:
        return None
    typ = struct.unpack_from("<I", raw, 8)[0]
    if typ == 1:
        w, h = struct.unpack_from("<II", raw, 12)
    else:
        w, h = struct.unpack_from("<I", raw, 12)[0], struct.unpack_from("<I", raw, 24)[0]
    return (w, h) if w and h else None


# Bytes of the clip read; the probe needs only the first access units.
READ_CAP = 8 << 20


def hevc_access_units(data):
    """Split an HEVC Annex B stream into access units, one per OUTPUT buffer.
    iris does not set V4L2_FMT_FLAG_CONTINUOUS_BYTESTREAM on its OUTPUT
    formats, so a buffer must hold whole frames. A new access unit starts at
    a VPS, SPS, PPS, AUD or prefix SEI, or at a slice whose
    first_slice_segment_in_pic_flag is set, once the current one holds a
    slice. Returns [] when the data has no start code."""
    starts = []
    i = data.find(b"\x00\x00\x01")
    while i >= 0:
        starts.append(i - 1 if i > 0 and data[i - 1] == 0 else i)
        i = data.find(b"\x00\x00\x01", i + 3)
    if not starts:
        return []
    units, cur, has_slice = [], starts[0], False
    for st in starts:
        hdr = data.find(b"\x00\x00\x01", st) + 3
        if hdr + 2 >= len(data):
            break
        kind = (data[hdr] >> 1) & 0x3F
        vcl = kind < 32
        first_slice = vcl and bool(data[hdr + 2] & 0x80)
        if has_slice and (first_slice or kind in (32, 33, 34, 35, 39)):
            units.append(data[cur:st])
            cur, has_slice = st, False
        has_slice = has_slice or vcl
    units.append(data[cur:])
    return units


def mkfmt(typ, w=0, h=0, pf=0, size=0):
    b = bytearray(SZ_FMT)
    struct.pack_into("<I", b, 0, typ)
    struct.pack_into("<IIII", b, 8, w, h, pf, 0)
    if size:
        struct.pack_into("<I", b, 8 + 20, size)
        b[8 + 180] = 1
    return b


def parse_fmt(raw):
    w, h, pf, fld, cs = struct.unpack_from("<IIIII", raw, 8)
    base = 8 + 20 + 160
    return {"width": w, "height": h, "pixelformat": name(pf),
            "colorspace": cs, "ycbcr_enc": raw[base + 2],
            "quantization": raw[base + 3], "xfer_func": raw[base + 4],
            "planes": raw[8 + 180],
            "sizeimage": struct.unpack_from("<I", raw, 8 + 20)[0]}


def emit(k, v):
    print("%s=%s" % (k, v))
    sys.stdout.flush()


OPEN_ERRORS = []


def find_node(codec, node):
    want = FOURCC[codec]
    nodes = [node] if node else sorted(glob.glob("/dev/video*"))
    for n in nodes:
        try:
            fd = os.open(n, os.O_RDWR | os.O_NONBLOCK)
        except OSError as e:
            if e.errno in (errno.EBUSY, errno.EMFILE, errno.ENOMEM):
                OPEN_ERRORS.append((n, e.errno))
            continue
        try:
            drv, card, caps = querycap(fd)
            if not caps & 0x4000:
                os.close(fd)
                continue
            if enum_fmts(fd, OUT).count(want) and enum_fmts(fd, CAP):
                return fd, n, drv, card
        except OSError:
            pass
        os.close(fd)
    return None


def count_sessions(node, limit):
    """Open <node> up to <limit> times at once, holding every descriptor, and
    print how many opens succeeded before the driver refused one, and the
    errno of that refusal. iris_add_session returns EBUSY at
    max_session_count; venus and msm_vidc refuse a further instance with
    EAGAIN or ENOMEM."""
    fds, stop = [], "limit"
    try:
        while len(fds) < limit:
            try:
                fds.append(os.open(node, os.O_RDWR | os.O_NONBLOCK))
            except OSError as e:
                stop = errno.errorcode.get(e.errno, str(e.errno))
                break
    finally:
        for fd in fds:
            os.close(fd)
    emit("node", node)
    emit("sessions", len(fds))
    emit("stop", stop)
    return 0 if fds else 1


def main():
    if len(sys.argv) == 4 and sys.argv[1] == "--sessions":
        return count_sessions(sys.argv[2], int(sys.argv[3]))
    codec, clip, timeout = sys.argv[1], sys.argv[2], float(sys.argv[3])
    node = sys.argv[4] if len(sys.argv) > 4 else ""
    ready, release = (sys.argv[5], sys.argv[6]) if len(sys.argv) > 6 else ("", "")
    found = find_node(codec, node)
    if not found:
        if OPEN_ERRORS:
            emit("status", "open-busy")
            emit("open_errno", ",".join("%s:%s" % (n, errno.errorcode.get(e, e))
                                        for n, e in OPEN_ERRORS))
            return 5
        emit("status", "no-node")
        return 3
    fd, n, drv, card = found
    emit("node", n)
    emit("driver", drv)
    emit("card", card)
    emit("output_formats", ",".join(enum_fmts(fd, OUT)))
    emit("capture_formats_before", ",".join(enum_fmts(fd, CAP)))
    data = open(clip, "rb").read(READ_CAP)
    frames = []
    if data[:4] == b"DKIF":
        # IVF container: the driver takes one bare frame per buffer.
        pos = struct.unpack_from("<H", data, 6)[0]
        while pos + 12 <= len(data):
            n = struct.unpack_from("<I", data, pos)[0]
            if pos + 12 + n > len(data):
                break  # cut by the read cap, never queue a partial frame
            frames.append(data[pos + 12:pos + 12 + n])
            pos += 12 + n
        emit("container", "ivf frames=%d" % len(frames))
    elif codec == "hevc":
        frames = hevc_access_units(data)
        if len(data) >= READ_CAP and len(frames) > 1:
            frames = frames[:-1]  # the read cap cut the last access unit
        emit("container", "annexb access_units=%d" % len(frames))
    # Queue at most the first four frames or access units, which is enough
    # for SOURCE_CHANGE, and size the OUTPUT buffer to the largest of them
    # (at least 1 MiB, at most the 8 MiB read cap) so that none is cut.
    frames = frames[:4]
    size = max([1 << 20] + [len(f) for f in frames])
    emit("clip_bytes", len(data))
    emit("output_buffer_bytes", size)
    pf = fcc(FOURCC[codec])
    call(fd, S_FMT, mkfmt(OUT, 0, 0, pf, size))
    # The stateful decoder spec lets the client leave the coded size 0 or
    # give a placeholder that SOURCE_CHANGE replaces. msm_vidc rejects
    # STREAMON(OUTPUT) with EINVAL below its minimum frame size, so give the
    # smallest size the driver enumerates for the coded format.
    hint = min_framesize(fd, pf)
    if hint:
        call(fd, S_FMT, mkfmt(OUT, hint[0], hint[1], pf, size))
        emit("output_size_hint", "%dx%d" % hint)
    else:
        emit("output_size_hint", "0x0 (VIDIOC_ENUM_FRAMESIZES gave no size)")
    sub = bytearray(32)
    struct.pack_into("<I", sub, 0, EV_SRC)
    call(fd, SUBSCRIBE, sub)
    rq = bytearray(20)
    struct.pack_into("<III", rq, 0, 4, OUT, MEMMAP)
    cnt = struct.unpack_from("<I", call(fd, REQBUFS, rq), 0)[0]
    maps, off = [], 0
    for i in range(cnt):
        # Queue only buffers that carry stream data. A buffer with
        # bytesused 0 is not an empty buffer for drivers without
        # allow_zero_bytesused (iris): vb2 then passes the whole buffer
        # length, so the firmware would parse stale memory.
        if frames:
            if i >= len(frames) or not frames[i]:
                break
        elif off >= len(data):
            break
        pl = bytearray(SZ_PLANE)
        buf = bytearray(SZ_BUF)
        pbuf = ctypes.create_string_buffer(bytes(pl), SZ_PLANE)
        struct.pack_into("<IIIIII", buf, 0, i, OUT, 0, 0, 0, 0)
        struct.pack_into("<I", buf, 60, MEMMAP)
        struct.pack_into("<Q", buf, 64, ctypes.addressof(pbuf))
        struct.pack_into("<I", buf, 72, 1)
        cb = ctypes.create_string_buffer(bytes(buf), SZ_BUF)
        struct.pack_into("<Q", cb, 64, ctypes.addressof(pbuf))
        fcntl.ioctl(fd, QUERYBUF, cb, True)
        length = struct.unpack_from("<I", pbuf, 4)[0]
        moff = struct.unpack_from("<I", pbuf, 8)[0]
        mm = mmap.mmap(fd, length, mmap.MAP_SHARED,
                       mmap.PROT_READ | mmap.PROT_WRITE, offset=moff)
        if frames:
            chunk = frames[i][:length] if i < len(frames) else b""
        else:
            chunk = data[off:off + length]
            off += len(chunk)
        if not chunk:
            mm.close()
            break
        mm[:len(chunk)] = chunk
        struct.pack_into("<I", pbuf, 0, len(chunk))
        fcntl.ioctl(fd, QBUF, cb, True)
        maps.append((mm, pbuf, cb))
    emit("output_buffers_queued", "%d of %d" % (len(maps), cnt))
    if not maps:
        emit("status", "empty-clip")
        return 6
    t0 = time.monotonic()
    fcntl.ioctl(fd, STREAMON, struct.pack("<I", OUT))
    po = select.poll()
    po.register(fd, select.POLLPRI)
    end = time.monotonic() + timeout
    got = False
    while time.monotonic() < end and not got:
        if not po.poll(500):
            continue
        while True:
            try:
                ev = call(fd, DQEVENT, bytes(SZ_EV))
            except OSError:
                break
            if struct.unpack_from("<I", ev, 0)[0] == EV_SRC:
                got = True
    if not got:
        emit("status", "no-source-change")
        return 4
    emit("status", "source-change")
    emit("source_change_ms", "%.1f" % ((time.monotonic() - t0) * 1000))
    fmts = enum_fmts(fd, CAP)
    emit("capture_formats", ",".join(fmts))
    cur = parse_fmt(call(fd, G_FMT, mkfmt(CAP)))
    for k in sorted(cur):
        emit("g_fmt." + k, cur[k])
    for f in fmts:
        try:
            r = parse_fmt(call(fd, S_FMT, mkfmt(CAP, 0, 0, fcc(f))))
            emit("s_fmt." + f, r["pixelformat"])
        except OSError as e:
            emit("s_fmt." + f, "errno%d" % e.errno)
    if ready:
        open(ready, "w").close()
        t_hold = time.monotonic()
        while not os.path.exists(release) and time.monotonic() < t_hold + timeout:
            time.sleep(0.05)
        if os.path.exists(release):
            emit("hold", "released")
        else:
            # Withdraw the ready mark before closing, so a barrier still
            # counting does not take this session as held.
            os.remove(ready)
            emit("hold", "timeout")
        emit("held_ms", "%.0f" % ((time.monotonic() - t_hold) * 1000))
    try:
        fcntl.ioctl(fd, STREAMOFF, struct.pack("<I", OUT))
        rq = bytearray(20)
        struct.pack_into("<III", rq, 0, 0, OUT, MEMMAP)
        for mm, _, _ in maps:
            mm.close()
        call(fd, REQBUFS, rq)
    except OSError as e:
        emit("cleanup_errno", e.errno)
    os.close(fd)
    return 0


if __name__ == "__main__":
    sys.exit(main())
