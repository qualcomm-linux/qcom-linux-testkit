#!/usr/bin/env python3
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
"""Stateful V4L2 decoder client for dynamic resolution change (DRC) tests.

Subcommands:
  caps  find a stateful MPLANE decoder node for a codec and print its limits.
  drc   decode concatenated segments of different resolutions in ONE decoder
        instance and compare every segment with a reference decode of that
        segment alone in a fresh instance.

Exit status: 0 PASS, 1 FAIL, 2 SKIP (capability absent), 3 stream build error.
The last stdout line is "DRC_RESULT=<PASS|FAIL|SKIP|BUILD> <reason>".
"""
import argparse
import ctypes
import errno
import fcntl
import glob
import hashlib
import mmap
import os
import re
import select
import struct
import sys
import time

C = ctypes


def _ioc(d, nr, size):
    return (d << 30) | (size << 16) | (ord('V') << 8) | nr


def IOR(nr, s):
    return _ioc(2, nr, C.sizeof(s))


def IOW(nr, s):
    return _ioc(1, nr, C.sizeof(s))


def IOWR(nr, s):
    return _ioc(3, nr, C.sizeof(s))


class Cap(C.Structure):
    _fields_ = [("driver", C.c_char * 16), ("card", C.c_char * 32),
                ("bus_info", C.c_char * 32), ("version", C.c_uint32),
                ("capabilities", C.c_uint32), ("device_caps", C.c_uint32),
                ("reserved", C.c_uint32 * 3)]


class FmtDesc(C.Structure):
    _fields_ = [("index", C.c_uint32), ("type", C.c_uint32),
                ("flags", C.c_uint32), ("description", C.c_char * 32),
                ("pixelformat", C.c_uint32), ("mbus_code", C.c_uint32),
                ("reserved", C.c_uint32 * 3)]


class PlanePix(C.Structure):
    _fields_ = [("sizeimage", C.c_uint32), ("bytesperline", C.c_uint16),
                ("reserved", C.c_uint16 * 6)]


class PixMp(C.Structure):
    _fields_ = [("width", C.c_uint32), ("height", C.c_uint32),
                ("pixelformat", C.c_uint32), ("field", C.c_uint32),
                ("colorspace", C.c_uint32), ("plane_fmt", PlanePix * 8),
                ("num_planes", C.c_uint8), ("flags", C.c_uint8),
                ("ycbcr_enc", C.c_uint8), ("quantization", C.c_uint8),
                ("xfer_func", C.c_uint8), ("reserved", C.c_uint8 * 7)]


class FmtU(C.Union):
    _fields_ = [("pix_mp", PixMp), ("raw", C.c_uint8 * 200),
                ("align", C.c_uint64)]


class Format(C.Structure):
    _fields_ = [("type", C.c_uint32), ("fmt", FmtU)]


class Rect(C.Structure):
    _fields_ = [("left", C.c_int32), ("top", C.c_int32),
                ("width", C.c_uint32), ("height", C.c_uint32)]


class Selection(C.Structure):
    _fields_ = [("type", C.c_uint32), ("target", C.c_uint32),
                ("flags", C.c_uint32), ("r", Rect),
                ("reserved", C.c_uint32 * 9)]


class ReqBufs(C.Structure):
    _fields_ = [("count", C.c_uint32), ("type", C.c_uint32),
                ("memory", C.c_uint32), ("capabilities", C.c_uint32),
                ("flags", C.c_uint8), ("reserved", C.c_uint8 * 3)]


class Timeval(C.Structure):
    _fields_ = [("sec", C.c_long), ("usec", C.c_long)]


class Timecode(C.Structure):
    _fields_ = [("type", C.c_uint32), ("flags", C.c_uint32),
                ("frames", C.c_uint8), ("seconds", C.c_uint8),
                ("minutes", C.c_uint8), ("hours", C.c_uint8),
                ("userbits", C.c_uint8 * 4)]


class PlaneM(C.Union):
    _fields_ = [("mem_offset", C.c_uint32), ("userptr", C.c_ulong),
                ("fd", C.c_int32)]


class Plane(C.Structure):
    _fields_ = [("bytesused", C.c_uint32), ("length", C.c_uint32),
                ("m", PlaneM), ("data_offset", C.c_uint32),
                ("reserved", C.c_uint32 * 11)]


class BufM(C.Union):
    _fields_ = [("offset", C.c_uint32), ("userptr", C.c_ulong),
                ("planes", C.c_void_p), ("fd", C.c_int32)]


class Buffer(C.Structure):
    _fields_ = [("index", C.c_uint32), ("type", C.c_uint32),
                ("bytesused", C.c_uint32), ("flags", C.c_uint32),
                ("field", C.c_uint32), ("timestamp", Timeval),
                ("timecode", Timecode), ("sequence", C.c_uint32),
                ("memory", C.c_uint32), ("m", BufM), ("length", C.c_uint32),
                ("reserved2", C.c_uint32), ("request_fd", C.c_int32)]


class Event(C.Structure):
    # The kernel union holds __s64 members, so u sits at offset 8.
    _fields_ = [("type", C.c_uint32), ("u", C.c_int64 * 8),
                ("pending", C.c_uint32),
                ("sequence", C.c_uint32), ("ts", C.c_long * 2),
                ("id", C.c_uint32), ("reserved", C.c_uint32 * 8)]


class EventSub(C.Structure):
    _fields_ = [("type", C.c_uint32), ("id", C.c_uint32),
                ("flags", C.c_uint32), ("reserved", C.c_uint32 * 5)]


class DecCmd(C.Structure):
    _fields_ = [("cmd", C.c_uint32), ("flags", C.c_uint32),
                ("raw", C.c_uint32 * 16), ("align", C.c_uint64 * 0)]


class FrmSize(C.Structure):
    _fields_ = [("index", C.c_uint32), ("pixel_format", C.c_uint32),
                ("type", C.c_uint32), ("u", C.c_uint32 * 6),
                ("reserved", C.c_uint32 * 2)]


EXPECTED_SIZES = {Selection: 64, Cap: 104, FmtDesc: 64, PixMp: 192, Format: 208,
                  ReqBufs: 20, Plane: 64, Buffer: 88, Event: 136,
                  EventSub: 32, DecCmd: 72, FrmSize: 44}

VIDIOC_QUERYCAP = IOR(0, Cap)
VIDIOC_ENUM_FMT = IOWR(2, FmtDesc)
VIDIOC_G_FMT = IOWR(4, Format)
VIDIOC_S_FMT = IOWR(5, Format)
VIDIOC_G_SELECTION = IOWR(94, Selection)
VIDIOC_REQBUFS = IOWR(8, ReqBufs)
VIDIOC_QUERYBUF = IOWR(9, Buffer)
VIDIOC_QBUF = IOWR(15, Buffer)
VIDIOC_DQBUF = IOWR(17, Buffer)
VIDIOC_STREAMON = _ioc(1, 18, 4)
VIDIOC_STREAMOFF = _ioc(1, 19, 4)
VIDIOC_ENUM_FRAMESIZES = IOWR(74, FrmSize)
VIDIOC_DQEVENT = IOR(89, Event)
VIDIOC_SUBSCRIBE_EVENT = IOW(90, EventSub)
VIDIOC_DECODER_CMD = IOWR(96, DecCmd)

CAP_M2M_MPLANE = 0x4000
CAP_DEVICE_CAPS = 0x80000000
BUF_CAPTURE = 9
BUF_OUTPUT = 10
MEM_MMAP = 1
EVENT_SOURCE_CHANGE = 5
SRC_CH_RESOLUTION = 1
BUF_FLAG_ERROR = 0x40
BUF_FLAG_LAST = 0x00100000
DEC_CMD_STOP = 1
SEL_TGT_COMPOSE = 0x0100


def fourcc(s):
    return struct.unpack('<I', s.encode('ascii'))[0]


def fourcc_str(v):
    return struct.pack('<I', v).decode('ascii', 'replace')


CODECS = {'h264': fourcc('H264'), 'hevc': fourcc('HEVC'),
          'vp9': fourcc('VP90')}


NV12 = fourcc('NV12')
NM12 = fourcc('NM12')


class V4L2Error(Exception):
    pass


class Unhashable(Exception):
    """Capture format cannot be compared byte by byte."""


def visible_chunks(maps, used, geom):
    """Byte chunks of the visible picture of one NV12/NM12 capture buffer.

    The coded size is aligned up by the decoder (for example 1080 -> 1088
    lines, 320 -> 384 bytes per line) and the padding is not written by the
    decoder, so it differs between buffers and runs. Only the compose
    rectangle is hashed. geom is None, or a dict with pixfmt, strides,
    fmt_h and rect (left, top, width, height). Without usable geometry the
    whole used area is hashed, as before.
    """
    full = [m[:n] for m, n in zip(maps, used)]
    if not geom or not geom.get('rect') or not geom['strides'][0]:
        return full
    left, top, w, h = geom['rect']
    s0 = geom['strides'][0]
    uvw = (w + 1) & ~1
    uvl = left & ~1
    uvr0, uvr1 = top // 2, (top + h + 1) // 2
    if geom['pixfmt'] == NV12 and len(maps) == 1:
        ym = uvm = maps[0]
        ybase, uvbase, s1 = 0, s0 * geom['fmt_h'], s0
    elif geom['pixfmt'] == NM12 and len(maps) == 2 and geom['strides'][1]:
        ym, uvm = maps
        ybase, uvbase, s1 = 0, 0, geom['strides'][1]
    else:
        return full
    if left + w > s0 or uvl + uvw > s1 or \
            ybase + (top + h) * s0 > len(ym) or \
            uvbase + uvr1 * s1 > len(uvm):
        return full
    out = []
    for r in range(top, top + h):
        o = ybase + r * s0 + left
        out.append(ym[o:o + w])
    for r in range(uvr0, uvr1):
        o = uvbase + r * s1 + uvl
        out.append(uvm[o:o + uvw])
    return out


def xioctl(fd, req, arg):
    while True:
        try:
            return fcntl.ioctl(fd, req, arg)
        except OSError as e:
            if e.errno == errno.EINTR:
                continue
            raise


def now():
    return time.monotonic()


# ---------------------------------------------------------------- streams
def _nals(data):
    pos = []
    i = data.find(b'\x00\x00\x01')
    while i >= 0:
        pos.append(i)
        i = data.find(b'\x00\x00\x01', i + 3)
    out = []
    for k, sc in enumerate(pos):
        start = sc - 1 if sc > 0 and data[sc - 1] == 0 else sc
        end = len(data)
        if k + 1 < len(pos):
            nxt = pos[k + 1]
            end = nxt - 1 if data[nxt - 1] == 0 else nxt
        out.append((start, end, sc + 3))
    return out


def split_aus(data, codec):
    """Split an Annex-B stream into access units (list of bytes)."""
    if codec == 'vp9':
        return split_ivf(data)
    aus = []
    cur = []
    has_vcl = False
    for start, end, hdr in _nals(data):
        if hdr >= len(data):
            continue
        b = data[hdr]
        if codec == 'h264':
            t = b & 0x1f
            vcl = 1 <= t <= 5
            first = vcl and hdr + 1 < len(data) and (data[hdr + 1] & 0x80)
            bound = t in (6, 7, 8, 9)
        else:
            t = (b >> 1) & 0x3f
            vcl = t <= 31
            first = vcl and hdr + 2 < len(data) and (data[hdr + 2] & 0x80)
            bound = t in (32, 33, 34, 35, 39)
        if (vcl and has_vcl and first) or (bound and has_vcl):
            aus.append(b''.join(cur))
            cur = []
            has_vcl = False
        cur.append(data[start:end])
        if vcl:
            has_vcl = True
    if cur:
        aus.append(b''.join(cur))
    return aus


def split_ivf(data):
    if data[:4] != b'DKIF':
        raise V4L2Error('not an IVF file')
    hl = struct.unpack_from('<H', data, 6)[0]
    off = hl
    out = []
    while off + 12 <= len(data):
        sz = struct.unpack_from('<I', data, off)[0]
        out.append(data[off + 12:off + 12 + sz])
        off += 12 + sz
    return out


# ---------------------------------------------------------------- device
class Dec:
    def __init__(self, dev):
        self.dev = dev
        self.fd = os.open(dev, os.O_RDWR | os.O_NONBLOCK)
        self.out = []
        self.cap = []
        self.cap_on = False

    def close(self):
        self._free(self.cap, BUF_CAPTURE)
        self._free(self.out, BUF_OUTPUT)
        try:
            os.close(self.fd)
        except OSError:
            pass

    def _free(self, bufs, btype):
        for b in bufs:
            for m in b['maps']:
                try:
                    m.close()
                except (BufferError, ValueError):
                    pass
        if bufs:
            try:
                rb = ReqBufs(count=0, type=btype, memory=MEM_MMAP)
                xioctl(self.fd, VIDIOC_REQBUFS, rb)
            except OSError:
                pass
        del bufs[:]

    def g_fmt(self, btype):
        f = Format()
        f.type = btype
        xioctl(self.fd, VIDIOC_G_FMT, f)
        return f.fmt.pix_mp

    def s_fmt_cap_linear(self):
        """Select a linear NV12 capture format (single plane first, then
        NV12M). Compressed (UBWC) output cannot be compared byte by byte."""
        cur = self.g_fmt(BUF_CAPTURE)
        for pix, npl in ((NV12, 1), (NM12, 2)):
            if cur.pixelformat == pix:
                break
            f = Format()
            f.type = BUF_CAPTURE
            p = f.fmt.pix_mp
            p.width, p.height = cur.width, cur.height
            p.pixelformat, p.num_planes = pix, npl
            try:
                xioctl(self.fd, VIDIOC_S_FMT, f)
            except OSError:
                continue
            cur = self.g_fmt(BUF_CAPTURE)
            if cur.pixelformat == pix:
                break
        return cur

    def g_compose(self):
        """Visible rectangle of the capture queue or None."""
        s = Selection()
        s.type, s.target = BUF_CAPTURE, SEL_TGT_COMPOSE
        try:
            xioctl(self.fd, VIDIOC_G_SELECTION, s)
        except OSError:
            return None
        if s.r.width == 0 or s.r.height == 0:
            return None
        return (s.r.left, s.r.top, s.r.width, s.r.height)

    def s_fmt_out(self, pixfmt, w, h, size):
        f = Format()
        f.type = BUF_OUTPUT
        p = f.fmt.pix_mp
        p.width, p.height, p.pixelformat, p.num_planes = w, h, pixfmt, 1
        p.plane_fmt[0].sizeimage = size
        xioctl(self.fd, VIDIOC_S_FMT, f)
        return f.fmt.pix_mp

    def subscribe(self):
        s = EventSub()
        s.type = EVENT_SOURCE_CHANGE
        xioctl(self.fd, VIDIOC_SUBSCRIBE_EVENT, s)

    def alloc(self, bufs, btype, count, nplanes):
        rb = ReqBufs(count=count, type=btype, memory=MEM_MMAP)
        xioctl(self.fd, VIDIOC_REQBUFS, rb)
        for i in range(rb.count):
            planes = (Plane * 8)()
            b = Buffer()
            b.type, b.memory, b.index, b.length = btype, MEM_MMAP, i, nplanes
            b.m.planes = C.addressof(planes)
            xioctl(self.fd, VIDIOC_QUERYBUF, b)
            maps = []
            for p in range(nplanes):
                maps.append(mmap.mmap(self.fd, planes[p].length,
                                      mmap.MAP_SHARED,
                                      mmap.PROT_READ | mmap.PROT_WRITE,
                                      offset=planes[p].m.mem_offset))
            bufs.append({'maps': maps, 'nplanes': nplanes})
        return rb.count

    def qbuf(self, btype, idx, nplanes, used=None):
        planes = (Plane * 8)()
        b = Buffer()
        b.type, b.memory, b.index, b.length = btype, MEM_MMAP, idx, nplanes
        b.m.planes = C.addressof(planes)
        if used is not None:
            planes[0].bytesused = used
        xioctl(self.fd, VIDIOC_QBUF, b)

    def dqbuf(self, btype, nplanes):
        """Return (index, flags, [bytesused...]) or None when EAGAIN."""
        planes = (Plane * 8)()
        b = Buffer()
        b.type, b.memory, b.length = btype, MEM_MMAP, nplanes
        b.m.planes = C.addressof(planes)
        try:
            xioctl(self.fd, VIDIOC_DQBUF, b)
        except OSError as e:
            if e.errno == errno.EAGAIN:
                return None
            # vb2_dqbuf returns EPIPE on a capture queue once the buffer
            # flagged V4L2_BUF_FLAG_LAST has been dequeued (drained).
            if e.errno == errno.EPIPE and btype == BUF_CAPTURE:
                self.cap_drained = True
                return None
            raise
        return b.index, b.flags, [planes[p].bytesused for p in range(nplanes)]

    def dqevent(self):
        ev = Event()
        try:
            xioctl(self.fd, VIDIOC_DQEVENT, ev)
        except OSError as e:
            if e.errno in (errno.ENOENT, errno.EAGAIN):
                return None
            raise
        changes = struct.unpack_from('<I', bytes(ev.u))[0]
        return ev.type, changes

    def streamon(self, btype):
        xioctl(self.fd, VIDIOC_STREAMON, C.c_int(btype))

    def streamoff(self, btype):
        xioctl(self.fd, VIDIOC_STREAMOFF, C.c_int(btype))

    def stop_cmd(self):
        c = DecCmd()
        c.cmd = DEC_CMD_STOP
        xioctl(self.fd, VIDIOC_DECODER_CMD, c)


def decode(dev, codec, aus, expect_events, timeout, log):
    """Decode all access units in one instance. Returns a result dict."""
    res = {'events': [], 'runs': [], 'errors': [], 'frames': 0,
           'wall': 0.0, 'first_frame_t': None, 'last_frame_t': None,
           't_start': 0.0}
    try:
        d = Dec(dev)
    except OSError as e:
        # a refusal at open (EBUSY/ENOMEM at instance capacity, ENOENT)
        # goes through the normal DRC_RESULT=FAIL path with its errno
        res['errors'].append('open %s failed: errno=%d %s'
                             % (dev, e.errno or 0, os.strerror(e.errno or 0)))
        res['fds'] = -1
        return res
    try:
        biggest = max(len(a) for a in aus)
        size = 1 << 20
        while size < biggest:
            size <<= 1
        pix = d.s_fmt_out(CODECS[codec], 640, 480, size)
        got = pix.plane_fmt[0].sizeimage
        if got < biggest:
            res['errors'].append('SKIP:output buffer %d bytes is smaller '
                                 'than the largest access unit %d bytes'
                                 % (got, biggest))
            return res
        d.subscribe()
        n_out = d.alloc(d.out, BUF_OUTPUT, 4, 1)
        free_out = list(range(n_out))
        run = None
        t0 = now()
        res['t_start'] = t0
        t_last = t0
        ai = 0
        eos = False
        last_seen = False
        forced = False

        def hash_frame(bi, flags, used):
            nonlocal run
            if flags & BUF_FLAG_ERROR:
                res['errors'].append('capture buffer %d flagged ERROR' % bi)
            tot = sum(used)
            if tot == 0 or run is None:
                return
            chunks = visible_chunks(d.cap[bi]['maps'], used, run['geom'])
            if sum(len(c) for c in chunks) >= tot and \
                    not run.get('full_logged'):
                run['full_logged'] = True
                log('WARN: no usable compose geometry, MD5 covers the whole '
                    'used buffer area including decoder padding')
            for chunk in chunks:
                run['md5'].update(chunk)
            run['frames'] += 1
            res['frames'] += 1
            res['last_frame_t'] = now()
            if res.get('first_frame_t') is None:
                res['first_frame_t'] = res['last_frame_t']
            if run['first_t'] is None:
                run['first_t'] = now()

        def on_change():
            nonlocal run, last_seen
            # A LAST buffer dequeued before this change belongs to the
            # drained old queue, never to the final STOP of the stream.
            last_seen = False
            t_ev = now()
            drain_ms = 0.0
            if d.cap_on:
                np_ = d.cap[0]['nplanes']
                silent = now()
                if getattr(d, 'cap_drained', False):
                    log('capture queue already drained (EPIPE after LAST '
                        'buffer), skipping the silence wait')
                while (not getattr(d, 'cap_drained', False) and
                       now() - silent < 1.0):
                    r = d.dqbuf(BUF_CAPTURE, np_)
                    if r is None:
                        time.sleep(0.01)
                        continue
                    silent = now()
                    hash_frame(*r)
                    if r[1] & BUF_FLAG_LAST:
                        break
                    d.qbuf(BUF_CAPTURE, r[0], np_)
                drain_ms = (now() - t_ev) * 1000.0
                d.streamoff(BUF_CAPTURE)
                d.cap_on = False
                d._free(d.cap, BUF_CAPTURE)
            t_re = now()
            f = d.s_fmt_cap_linear()
            if f.pixelformat not in (NV12, NM12):
                raise Unhashable(
                    'capture format %s of the decoder is not linear NV12 '
                    '(S_FMT to NV12/NM12 refused), compressed output '
                    'cannot be compared by MD5' % fourcc_str(f.pixelformat))
            npl = max(1, f.num_planes)
            cnt = d.alloc(d.cap, BUF_CAPTURE, 8, npl)
            rect = d.g_compose()
            geom = {'pixfmt': f.pixelformat, 'fmt_h': f.height,
                    'rect': rect,
                    'strides': [f.plane_fmt[0].bytesperline,
                                f.plane_fmt[1].bytesperline]}
            for i in range(cnt):
                d.qbuf(BUF_CAPTURE, i, npl)
            d.streamon(BUF_CAPTURE)
            d.cap_on = True
            d.cap_drained = False
            ms = (now() - t_re) * 1000.0
            res['events'].append({'w': f.width, 'h': f.height,
                                  'fmt': fourcc_str(f.pixelformat),
                                  'planes': npl, 'bufs': cnt,
                                  'drain_ms': drain_ms, 'reconfig_ms': ms})
            run = {'w': f.width, 'h': f.height, 'frames': 0,
                   'md5': hashlib.md5(), 'first_t': None, 'ev_t': t_ev,
                   'fmt': fourcc_str(f.pixelformat), 'geom': geom,
                   'rect': rect}
            res['runs'].append(run)
            log('event #%d SOURCE_CHANGE: capture %s %dx%d planes=%d '
                'bufs=%d stride=%d compose=%s drain=%.1fms reconfig=%.1fms'
                % (len(res['events']), run['fmt'], f.width, f.height, npl,
                   cnt, geom['strides'][0],
                   'none' if rect is None else '%dx%d+%d+%d' % (
                       rect[2], rect[3], rect[0], rect[1]),
                   drain_ms, ms))

        # queue the first access units, then start the output queue
        while ai < len(aus) and free_out:
            idx = free_out.pop(0)
            n = len(aus[ai])
            d.out[idx]['maps'][0][0:n] = aus[ai]
            d.qbuf(BUF_OUTPUT, idx, 1, n)
            ai += 1
        d.streamon(BUF_OUTPUT)
        poller = select.poll()
        poller.register(d.fd, select.POLLIN | select.POLLOUT |
                        select.POLLPRI)
        while True:
            progress = False
            while True:
                ev = d.dqevent()
                if ev is None:
                    break
                progress = True
                if ev[0] == EVENT_SOURCE_CHANGE and ev[1] & SRC_CH_RESOLUTION:
                    on_change()
            if d.cap_on:
                np_ = d.cap[0]['nplanes']
                while True:
                    r = d.dqbuf(BUF_CAPTURE, np_)
                    if r is None:
                        break
                    progress = True
                    hash_frame(*r)
                    if r[1] & BUF_FLAG_LAST:
                        # only the LAST that follows the final STOP ends
                        # the stream; an earlier one is the old queue's
                        # drain at a resolution change
                        if eos:
                            last_seen = True
                        d.cap_drained = True
                        break
                    d.qbuf(BUF_CAPTURE, r[0], np_)
            while True:
                r = d.dqbuf(BUF_OUTPUT, 1)
                if r is None:
                    break
                progress = True
                free_out.append(r[0])
            while ai < len(aus) and free_out:
                idx = free_out.pop(0)
                n = len(aus[ai])
                d.out[idx]['maps'][0][0:n] = aus[ai]
                d.qbuf(BUF_OUTPUT, idx, 1, n)
                ai += 1
                progress = True
            # Drain only once the last expected source change was handled:
            # a stop issued while the final reconfiguration is pending
            # leaves the frames held for reordering (HEVC) in the decoder.
            short = expect_events is not None and \
                len(res['events']) < expect_events
            if short and ai >= len(aus) and not eos and \
                    len(free_out) == n_out and not progress and \
                    now() - t_last > min(5.0, timeout / 2.0):
                # a missing source change must not wait for the full timeout
                log('drain forced: only %d of %d source-change events '
                    'arrived after all access units were consumed'
                    % (len(res['events']), expect_events))
                forced = True
                short = False
            if ai >= len(aus) and not eos and len(free_out) == n_out and \
                    not short:
                d.stop_cmd()
                eos = True
                progress = True
            if eos and last_seen:
                enough = (expect_events is None or
                          len(res['events']) >= expect_events)
                if enough:
                    ev = d.dqevent()
                    if ev is None:
                        break
                    if ev[0] == EVENT_SOURCE_CHANGE and \
                            ev[1] & SRC_CH_RESOLUTION:
                        on_change()
                        last_seen = False
                elif forced:
                    break
                else:
                    last_seen = False
            if progress:
                t_last = now()
            elif now() - t_last > timeout:
                res['errors'].append(
                    'timeout after %.0fs without progress: events=%d '
                    'frames=%d fed=%d/%d eos=%s' % (
                        timeout, len(res['events']), res['frames'], ai,
                        len(aus), eos))
                break
            else:
                poller.poll(100)
        res['wall'] = now() - t0
        try:
            d.streamoff(BUF_OUTPUT)
            if d.cap_on:
                d.streamoff(BUF_CAPTURE)
        except OSError:
            pass
        return res
    except Unhashable as e:
        res['errors'].append('SKIP:' + str(e))
        return res
    except OSError as e:
        res['errors'].append('ioctl/open failed: errno=%d %s'
                             % (e.errno or 0, os.strerror(e.errno or 0)))
        return res
    finally:
        # sample while the device, buffers and mmaps are still open (after
        # streamoff), so a client-side leak is visible
        try:
            res['fds'] = len(os.listdir('/proc/self/fd'))
        except OSError:
            res['fds'] = -1
        d.close()


# ---------------------------------------------------------------- caps
def probe(dev, codec):
    """Return (is_decoder, maxw, maxh) for dev."""
    fd = os.open(dev, os.O_RDWR | os.O_NONBLOCK)
    try:
        cap = Cap()
        xioctl(fd, VIDIOC_QUERYCAP, cap)
        caps = cap.device_caps if cap.capabilities & CAP_DEVICE_CAPS \
            else cap.capabilities
        if not caps & CAP_M2M_MPLANE:
            return False, 0, 0
        found = False
        i = 0
        while True:
            fd_ = FmtDesc()
            fd_.index, fd_.type = i, BUF_OUTPUT
            try:
                xioctl(fd, VIDIOC_ENUM_FMT, fd_)
            except OSError:
                break
            if fd_.pixelformat == CODECS[codec]:
                found = True
            i += 1
        if not found:
            return False, 0, 0
        mw = mh = 0
        i = 0
        while True:
            fs = FrmSize()
            fs.index, fs.pixel_format = i, CODECS[codec]
            try:
                xioctl(fd, VIDIOC_ENUM_FRAMESIZES, fs)
            except OSError:
                break
            if fs.type == 1:
                w, h = fs.u[0], fs.u[1]
            else:
                w, h = fs.u[1], fs.u[4]
            mw, mh = max(mw, w), max(mh, h)
            i += 1
        return True, mw, mh
    finally:
        os.close(fd)


VIDEO_DRIVER_NAME = re.compile(r'iris|venus|vidc', re.I)
ABSENT_ERRNOS = (errno.ENOENT, errno.ENODEV, errno.ENXIO)


def node_name(dev):
    """V4L2 device name from sysfs ('' when unreadable)."""
    try:
        with open('/sys/class/video4linux/%s/name' % os.path.basename(dev)) as f:
            return f.read().strip()
    except OSError:
        return ''


def find_decoder(codec, dev):
    """Return (dev, maxw, maxh, seen, open_errors). open_errors lists the
    video-driver nodes (sysfs name iris/venus/vidc) whose open failed with
    an errno that does not mean "gone", e.g. a firmware boot failure in
    the driver's open()."""
    cands = [dev] if dev else sorted(glob.glob('/dev/video*'))
    seen = []
    open_errors = []
    for c in cands:
        try:
            ok, w, h = probe(c, codec)
        except OSError as e:
            en = e.errno or 0
            name = node_name(c)
            seen.append('%s(%s):errno=%d' % (c, name or '?', en))
            if en not in ABSENT_ERRNOS and VIDEO_DRIVER_NAME.search(name):
                open_errors.append('%s (%s) open failed: errno=%d %s'
                                   % (c, name, en, os.strerror(en)))
            continue
        seen.append('%s:%s' % (c, 'decoder' if ok else 'no-%s-decode' % codec))
        if ok:
            return c, w, h, seen, open_errors
    return None, 0, 0, seen, open_errors


def cmd_caps(a):
    dev, w, h, seen, open_errors = find_decoder(a.codec, a.dev)
    if dev is None and open_errors:
        # the video driver is bound but its node cannot be opened: shipped
        # but unusable, not an absent decoder
        print('video driver nodes that failed to open: %s' % '; '.join(open_errors))
        print('DRC_RESULT=FAIL %s' % open_errors[0])
        return 1
    if dev is None:
        print('no %s stateful decoder node among: %s'
              % (a.codec, ' '.join(seen) or '(no /dev/video*)'))
        print('DRC_RESULT=SKIP no %s decoder node (%s)'
              % (a.codec, ' '.join(seen) or 'no /dev/video*'))
        return 2
    print('DEV=%s MAXW=%d MAXH=%d' % (dev, w, h))
    return 0


# ---------------------------------------------------------------- drc
def cmd_drc(a):
    def log(m):
        print('[drc] ' + m)
        sys.stdout.flush()

    codec = a.codec
    files = [f for f in a.segments.split(',') if f]
    sizes = [s for s in a.sizes.split(',') if s] if a.sizes else []
    dev = a.dev
    if not dev:
        dev, w, h, seen, open_errors = find_decoder(codec, None)
        if dev is None and open_errors:
            print('DRC_RESULT=FAIL %s' % open_errors[0])
            return 1
        if dev is None:
            print('DRC_RESULT=SKIP no %s decoder node (%s)'
                  % (codec, ' '.join(seen) or 'no /dev/video*'))
            return 2
    segs = []
    for f in files:
        try:
            with open(f, 'rb') as fh:
                data = fh.read()
        except OSError as e:
            print('DRC_RESULT=BUILD cannot read segment %s: %s' % (f, e))
            return 3
        try:
            aus = split_aus(data, codec)
        except V4L2Error as e:
            print('DRC_RESULT=BUILD %s: %s' % (f, e))
            return 3
        if not aus:
            print('DRC_RESULT=BUILD segment %s has no access units' % f)
            return 3
        segs.append(aus)
    if a.seg_frames and codec != 'vp9':
        for f, aus in zip(files, segs):
            if len(aus) != a.seg_frames:
                print('DRC_RESULT=BUILD segment %s has %d access units, '
                      'encoder was asked for %d' % (f, len(aus),
                                                    a.seg_frames))
                return 3
    log('dev=%s codec=%s segments=%d total_aus=%d timeout=%ss'
        % (dev, codec, len(segs), sum(len(s) for s in segs), a.timeout))
    refs = []
    if codec != 'vp9' and a.reference:
        for i, aus in enumerate(segs):
            r = decode(dev, codec, aus, 1, a.timeout, log)
            if r['errors']:
                for e in r['errors']:
                    if e.startswith('SKIP:'):
                        print('DRC_RESULT=SKIP ' + e[5:])
                        return 2
                print('reference decode of segment %d failed: %s'
                      % (i, '; '.join(r['errors'])))
                print('DRC_RESULT=FAIL reference decode of segment %d '
                      '(%s) failed: %s' % (i, files[i], r['errors'][0]))
                return 1
            run = r['runs'][0] if r['runs'] else None
            refs.append((run['frames'], run['md5'].hexdigest(),
                         run['w'], run['h']) if run else (0, '', 0, 0))
            log('reference seg %d: frames=%d md5=%s fmt=%s'
                % (i, refs[-1][0], refs[-1][1], '%dx%d' % refs[-1][2:]))
    if a.start_file:
        try:
            open('%s.ready.%d' % (a.start_file, os.getpid()), 'w').close()
        except OSError as e:
            print('DRC_RESULT=FAIL cannot signal barrier %s: %s'
                  % (a.start_file, e))
            return 1
        t_end = now() + a.timeout * 3
        while not os.path.exists(a.start_file) and now() < t_end:
            time.sleep(0.05)
        if not os.path.exists(a.start_file):
            print('DRC_RESULT=FAIL start barrier %s not released within %ds'
                  % (a.start_file, int(a.timeout * 3)))
            return 1
        log('barrier released, starting main decode')
    allaus = [x for s in segs for x in s]
    expect = len(segs) if codec != 'vp9' else a.expect_changes + 1
    r = decode(dev, codec, allaus, expect, a.timeout, log)
    for e in r['errors']:
        if e.startswith('SKIP:'):
            print('DRC_RESULT=SKIP ' + e[5:])
            return 2
    fails = []
    for e in r['errors']:
        fails.append(e)
    ev = r['events']
    if len(ev) != expect:
        fails.append('expected %d SOURCE_CHANGE(resolution) events (1 '
                     'initial + %d changes), got %d'
                     % (expect, expect - 1, len(ev)))
    print('seg | expect | aus | ref_frames | drc_frames | md5 | '
          'capture_fmt | result')
    tot_exp = 0
    for i, aus in enumerate(segs if codec != 'vp9' else []):
        tot_exp += len(aus)
        run = r['runs'][i] if i < len(r['runs']) else None
        exp = sizes[i] if i < len(sizes) else '?'
        if run is None:
            fails.append('segment %d: no capture run (event missing)' % i)
            print('%d | %s | %d | - | - | - | - | FAIL' % (i, exp, len(aus)))
            continue
        bad = []
        if exp != '?':
            ew, eh = [int(x) for x in exp.split('x')]
            if run.get('rect'):
                # visible rectangle reported by VIDIOC_G_SELECTION
                if run['rect'][2:] != (ew, eh):
                    bad.append('compose rectangle %dx%d does not match '
                               'stream %dx%d (capture format %dx%d)'
                               % (run['rect'][2], run['rect'][3], ew, eh,
                                  run['w'], run['h']))
            elif not (ew <= run['w'] <= ew + 64 and
                      eh <= run['h'] <= eh + 32):
                # no selection API: the coded size is aligned up by the
                # decoder (320 -> 384 and 240 -> 256 seen on LAVA)
                bad.append('capture format %dx%d does not match stream '
                           '%dx%d' % (run['w'], run['h'], ew, eh))
        if run['frames'] != len(aus):
            bad.append('frames %d != %d access units'
                       % (run['frames'], len(aus)))
        if refs:
            if run['frames'] != refs[i][0]:
                bad.append('frames %d != reference %d'
                           % (run['frames'], refs[i][0]))
            if run['md5'].hexdigest() != refs[i][1]:
                bad.append('md5 %s != reference %s'
                           % (run['md5'].hexdigest(), refs[i][1]))
        if run['frames'] == 0:
            bad.append('no frames decoded')
        print('%d | %s | %d | %s | %d | %s | %s %dx%d | %s' % (
            i, exp, len(aus), refs[i][0] if refs else '-', run['frames'],
            run['md5'].hexdigest()[:12], run['fmt'], run['w'], run['h'],
            'FAIL' if bad else 'ok'))
        for b in bad:
            fails.append('segment %d (%s): %s' % (i, exp, b))
    if codec == 'vp9':
        tot_exp = len(allaus)
        for i, run in enumerate(r['runs']):
            print('%d | - | - | - | %d | %s | %s %dx%d | -' % (
                i, run['frames'], run['md5'].hexdigest()[:12], run['fmt'],
                run['w'], run['h']))
    if r['frames'] != tot_exp:
        fails.append('total frames %d != expected %d'
                     % (r['frames'], tot_exp))
    lat = [x['reconfig_ms'] for x in ev[1:]]
    first = [(rn['first_t'] - rn['ev_t']) * 1000.0 for rn in r['runs'][1:]
             if rn['first_t'] is not None]
    if lat:
        print('DRC_METRIC reconfig_ms=%s' % ','.join('%.2f' % x for x in lat))
    if first:
        print('DRC_METRIC change_to_first_frame_ms=%s'
              % ','.join('%.2f' % x for x in first))
    # fps: first to last decoded frame, so the end-of-stream drain wait and
    # the setup before the first frame are excluded; reconfiguration between
    # segments stays in (it is part of a dynamic-resolution stream).
    ffs = r.get('first_frame_t')
    lfs = r.get('last_frame_t')
    if ffs is not None and lfs is not None and lfs > ffs and \
            r['frames'] > 1:
        print('DRC_METRIC fps=%.2f' % ((r['frames'] - 1) / (lfs - ffs)))
    if r['wall'] > 0:
        print('DRC_METRIC wall_fps=%.2f' % (r['frames'] / r['wall']))
    if lfs is not None:
        # CLOCK_MONOTONIC is system wide: the concurrency suite intersects
        # these intervals across instances.
        print('DRC_METRIC span_s=%.6f,%.6f' % (r['t_start'], lfs))
    print('DRC_METRIC fds=%d' % r.get('fds', -1))
    print('DRC_METRIC changes=%d frames=%d' % (max(0, len(ev) - 1),
                                              r['frames']))
    if fails:
        for f in fails:
            print('[drc] FAIL: ' + f)
        print('DRC_RESULT=FAIL %s (and %d more)' % (fails[0], len(fails) - 1))
        return 1
    print('DRC_RESULT=PASS %d segments, %d frames, %d resolution changes '
          'in one instance' % (len(segs) if codec != 'vp9' else len(ev),
                               r['frames'], len(ev) - 1))
    return 0


def self_check():
    bad = []
    for cls, sz in EXPECTED_SIZES.items():
        if C.sizeof(cls) != sz:
            bad.append('%s=%d!=%d' % (cls.__name__, C.sizeof(cls), sz))
    if bad:
        print('struct size mismatch (64-bit layout expected): '
              + ' '.join(bad))
        return 1
    offs = {(Event, 'u'): 8, (Event, 'pending'): 72, (Event, 'id'): 96,
            (Buffer, 'm'): 64, (Plane, 'm'): 8, (Format, 'fmt'): 8,
            (FrmSize, 'u'): 12}
    for (cls, fld), off in offs.items():
        got = getattr(cls, fld).offset
        if got != off:
            bad.append('%s.%s offset %d!=%d' % (cls.__name__, fld, got, off))
    if bad:
        print('struct layout mismatch: ' + ' '.join(bad))
        return 1
    print('struct layout ok')
    return 0


def main(argv):
    ap = argparse.ArgumentParser(description=__doc__)
    sub = ap.add_subparsers(dest='cmd')
    c = sub.add_parser('caps')
    c.add_argument('--dev', default='')
    c.add_argument('--codec', choices=sorted(CODECS), required=True)
    d = sub.add_parser('drc')
    d.add_argument('--dev', default='')
    d.add_argument('--codec', choices=sorted(CODECS), required=True)
    d.add_argument('--segments', required=True)
    d.add_argument('--sizes', default='')
    d.add_argument('--seg-frames', type=int, default=0)
    d.add_argument('--timeout', type=float, default=20.0)
    d.add_argument('--reference', type=int, choices=(0, 1), default=1)
    d.add_argument('--expect-changes', type=int, default=1)
    d.add_argument('--start-file', default='')
    sub.add_parser('selfcheck')
    a = ap.parse_args(argv)
    if a.cmd == 'caps':
        return cmd_caps(a)
    if a.cmd == 'drc':
        return cmd_drc(a)
    if a.cmd == 'selfcheck':
        return self_check()
    ap.print_usage()
    return 64


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
