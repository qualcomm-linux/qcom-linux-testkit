#!/usr/bin/env python3
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
"""Stateful V4L2 decoder format and colorimetry probe (multi-planar API).

Feeds the head of a bitstream to a decoder node, waits for the
V4L2_EVENT_SOURCE_CHANGE event, then prints key=value lines: the CAPTURE
formats the driver offers for that stream, the colorimetry of G_FMT and the
result of selecting each offered format with S_FMT. No frames are dequeued.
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


def main():
    codec, clip, timeout = sys.argv[1], sys.argv[2], float(sys.argv[3])
    node = sys.argv[4] if len(sys.argv) > 4 else ""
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
    data = open(clip, "rb").read(8 << 20)
    frames = []
    if data[:4] == b"DKIF":
        # IVF container: the driver takes one bare frame per buffer.
        pos = struct.unpack_from("<H", data, 6)[0]
        while pos + 12 <= len(data):
            n = struct.unpack_from("<I", data, pos)[0]
            frames.append(data[pos + 12:pos + 12 + n])
            pos += 12 + n
        emit("container", "ivf frames=%d" % len(frames))
    size = 1 << 20
    emit("clip_bytes", len(data))
    call(fd, S_FMT, mkfmt(OUT, 0, 0, fcc(FOURCC[codec]), size))
    sub = bytearray(32)
    struct.pack_into("<I", sub, 0, EV_SRC)
    call(fd, SUBSCRIBE, sub)
    rq = bytearray(20)
    struct.pack_into("<III", rq, 0, 4, OUT, MEMMAP)
    cnt = struct.unpack_from("<I", call(fd, REQBUFS, rq), 0)[0]
    maps, off = [], 0
    for i in range(cnt):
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
        mm[:len(chunk)] = chunk
        struct.pack_into("<I", pbuf, 0, len(chunk))
        fcntl.ioctl(fd, QBUF, cb, True)
        maps.append((mm, pbuf, cb))
    t0 = time.time()
    fcntl.ioctl(fd, STREAMON, struct.pack("<I", OUT))
    po = select.poll()
    po.register(fd, select.POLLPRI)
    end = time.time() + timeout
    got = False
    while time.time() < end and not got:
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
    emit("source_change_ms", "%.1f" % ((time.time() - t0) * 1000))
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
