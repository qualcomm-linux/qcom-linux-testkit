#!/usr/bin/env python3
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
"""Helper for Video_V4L2_Encode_Param_Matrix: raw input generation, a
minimal H.264/HEVC Annex-B parser (frame count, SPS profile, level, depth,
and the QP of every slice from its header), the ENUM_FRAMESIZES check and
the encoder frame rates (VIDIOC_G_PARM, VIDIOC_ENUM_FRAMEINTERVALS), and an
MPLANE encode client that sets a requested frame rate on its own handle."""
import ctypes
import errno
import fcntl
import mmap
import os
import select
import struct
import sys


def gen(path, width, height, frames, fmt):
    """Write a moving gradient (no proprietary YUV) as NV12 or P010."""
    ysz = width * height
    line = bytes((x * 255 // max(width - 1, 1)) & 0xFF for x in range(width))
    with open(path, "wb") as out:
        for n in range(frames):
            sh = (n * 7) % width
            row = line[sh:] + line[:sh]
            rows = []
            for y in range(height):
                k = (y * 3 + n * 5) & 0xFF
                rows.append(bytes((b + k) & 0xFF for b in row) if y % 16 == 0 else row)
            # rows differ per block of 16 lines, others reuse the rotated row
            ylum = bytearray()
            for y in range(height):
                ylum += rows[(y // 16) * 16]
            uv = bytes(((x + n * 3) & 0xFF) if x % 2 == 0 else ((128 + n) & 0xFF)
                       for x in range(width)) * (height // 2)
            if fmt == "P010":
                # Little-endian 16-bit samples with the 8-bit value in the
                # high byte (the 10 bits sit at the top), low byte 0.
                src = bytes(ylum) + uv
                buf = bytearray(2 * len(src))
                buf[1::2] = src
                out.write(bytes(buf))
            else:
                assert len(ylum) == ysz
                out.write(bytes(ylum) + uv)


def nals(data):
    pos = []
    i = data.find(b"\x00\x00\x01")
    while i >= 0:
        pos.append(i + 3)
        i = data.find(b"\x00\x00\x01", i + 3)
    for idx, p in enumerate(pos):
        end = pos[idx + 1] - 3 if idx + 1 < len(pos) else len(data)
        yield data[p:end].rstrip(b"\x00") if idx + 1 < len(pos) else data[p:end]


def unescape(b):
    return b.replace(b"\x00\x00\x03", b"\x00\x00")


class Bits:
    def __init__(self, b):
        self.b, self.p = b, 0

    def u(self, n):
        v = 0
        for _ in range(n):
            byte = self.b[self.p >> 3] if (self.p >> 3) < len(self.b) else 0
            v = (v << 1) | ((byte >> (7 - (self.p & 7))) & 1)
            self.p += 1
        return v

    def ue(self):
        z = 0
        while self.u(1) == 0 and z < 32:
            z += 1
        return (1 << z) - 1 + self.u(z) if z else 0

    def se(self):
        k = self.ue()
        return (k + 1) // 2 if k % 2 else -(k // 2)


def skip_scaling_list(b, size):
    last, nxt = 8, 8
    for _ in range(size):
        if nxt:
            nxt = (last + b.se() + 256) % 256
        last = nxt or last


def h264_sps(r):
    """Fields of an H.264 SPS (RBSP after the NAL header) that the slice
    header parse needs."""
    b = Bits(r[3:])
    sps = {"id": b.ue(), "chroma": 1, "sep": 0}
    if r[0] in HIGH:
        sps["chroma"] = b.ue()
        if sps["chroma"] == 3:
            sps["sep"] = b.u(1)
        b.ue()
        b.ue()
        b.u(1)
        if b.u(1):
            for i in range(8 if sps["chroma"] != 3 else 12):
                if b.u(1):
                    skip_scaling_list(b, 16 if i < 6 else 64)
    sps["frame_num_bits"] = b.ue() + 4
    sps["poc_type"] = b.ue()
    sps["poc_bits"] = 0
    sps["delta_zero"] = 1
    if sps["poc_type"] == 0:
        sps["poc_bits"] = b.ue() + 4
    elif sps["poc_type"] == 1:
        sps["delta_zero"] = b.u(1)
        b.se()
        b.se()
        for _ in range(b.ue()):
            b.se()
    b.ue()
    b.u(1)
    b.ue()
    b.ue()
    sps["frame_mbs_only"] = b.u(1)
    return sps


def h264_pps(r):
    b = Bits(r)
    pps = {"id": b.ue(), "sps": b.ue(), "cabac": b.u(1), "bottom": b.u(1)}
    if b.ue():
        return None  # slice groups (FMO), not produced by these encoders
    pps["l0"] = b.ue() + 1
    pps["l1"] = b.ue() + 1
    pps["wp"] = b.u(1)
    pps["wbi"] = b.u(2)
    pps["qp"] = 26 + b.se()
    b.se()
    b.se()
    b.u(1)
    b.u(1)
    pps["redundant"] = b.u(1)
    return pps


def skip_ref_list_mod(b):
    if b.u(1):
        while True:
            idc = b.ue()
            if idc == 3 or idc > 5:
                return
            b.ue()


def skip_weights(b, count, chroma):
    for _ in range(count):
        if b.u(1):
            b.se()
            b.se()
        if chroma and b.u(1):
            for _ in range(4):
                b.se()


def h264_slice_qp(n, spss, ppss):
    """QP of one slice (pic_init_qp + slice_qp_delta) and its type letter,
    or None when a parameter set is missing."""
    nal_ref, idr = n[0] >> 5 & 3, (n[0] & 0x1F) == 5
    b = Bits(unescape(n[1:]))
    b.ue()
    stype = b.ue() % 5
    pps = ppss.get(b.ue())
    sps = spss.get(pps["sps"]) if pps else None
    if not sps:
        return None
    if sps["sep"]:
        b.u(2)
    b.u(sps["frame_num_bits"])
    field = 0
    if not sps["frame_mbs_only"]:
        field = b.u(1)
        if field:
            b.u(1)
    if idr:
        b.ue()
    if sps["poc_type"] == 0:
        b.u(sps["poc_bits"])
        if pps["bottom"] and not field:
            b.se()
    elif sps["poc_type"] == 1 and not sps["delta_zero"]:
        b.se()
        if pps["bottom"] and not field:
            b.se()
    if pps["redundant"]:
        b.ue()
    if stype == 1:
        b.u(1)
    l0, l1 = pps["l0"], pps["l1"]
    if stype in (0, 1, 3) and b.u(1):
        l0 = b.ue() + 1
        if stype == 1:
            l1 = b.ue() + 1
    if stype not in (2, 4):
        skip_ref_list_mod(b)
        if stype == 1:
            skip_ref_list_mod(b)
    if (pps["wp"] and stype in (0, 3)) or (pps["wbi"] == 1 and stype == 1):
        chroma = sps["chroma"] != 0 and not sps["sep"]
        b.ue()
        if chroma:
            b.ue()
        skip_weights(b, l0, chroma)
        if stype == 1:
            skip_weights(b, l1, chroma)
    if nal_ref:
        if idr:
            b.u(2)
        elif b.u(1):
            while True:
                op = b.ue()
                if op == 0 or op > 6:
                    break
                if op in (1, 3):
                    b.ue()
                if op in (2, 3, 6):
                    b.ue()
                if op == 4:
                    b.ue()
    if pps["cabac"] and stype not in (2, 4):
        b.ue()
    return pps["qp"] + b.se(), "PBIPI"[stype]


def ceil_log2(v):
    """Ceil(Log2(v)) of the H.265 syntax, 0 for v <= 1."""
    return (v - 1).bit_length() if v > 1 else 0


def hevc_scaling_list(b):
    for size_id in range(4):
        for _ in range(0, 6, 3 if size_id == 3 else 1):
            if not b.u(1):
                b.ue()
                continue
            if size_id > 1:
                b.se()
            for _ in range(min(64, 1 << (4 + (size_id << 1)))):
                b.se()


def hevc_st_rps(b, idx, num, sets):
    """Parse st_ref_pic_set(idx) and return (pictures, used by the current
    picture) of it; <sets> holds the same of the SPS sets before it."""
    if idx and b.u(1):
        delta_idx = b.ue() + 1 if idx == num else 1
        b.u(1)
        b.ue()
        ref_pics = sets[idx - delta_idx][0]
        pics = used = 0
        for _ in range(ref_pics + 1):
            curr = b.u(1)
            if curr or b.u(1):
                pics += 1
                used += curr
        return pics, used
    neg, pos = b.ue(), b.ue()
    used = 0
    for _ in range(neg + pos):
        b.ue()
        used += b.u(1)
    return neg + pos, used


def hevc_sps(r):
    """SPS fields (after the 2-byte NAL header, unescaped) that the slice
    segment header depends on, up to sps_temporal_mvp_enabled_flag."""
    b = Bits(r)
    b.u(4)
    sub = b.u(3)
    b.u(1)
    b.p += 96
    present = [(b.u(1), b.u(1)) for _ in range(sub)]
    if sub:
        b.p += 2 * (8 - sub)
    for prof, lev in present:
        b.p += 88 * prof + 8 * lev
    s = {"id": b.ue()}
    chroma = b.ue()
    sep = b.u(1) if chroma == 3 else 0
    width, height = b.ue(), b.ue()
    if b.u(1):
        for _ in range(4):
            b.ue()
    b.ue()
    b.ue()
    s["poc_bits"] = b.ue() + 4
    for _ in range(0 if b.u(1) else sub, sub + 1):
        b.ue()
        b.ue()
        b.ue()
    min_cb = b.ue() + 3
    ctb = min_cb + b.ue()
    for _ in range(4):
        b.ue()
    if b.u(1) and b.u(1):
        hevc_scaling_list(b)
    b.u(1)
    s["sao"] = b.u(1)
    if b.u(1):
        b.u(4)
        b.u(4)
        b.ue()
        b.ue()
        b.u(1)
    num = b.ue()
    sets = []
    for i in range(num):
        sets.append(hevc_st_rps(b, i, num, sets))
    s["rps"], s["num_rps"] = sets, num
    s["lt"] = b.u(1)
    s["num_lt_sps"] = 0
    s["lt_used"] = []
    if s["lt"]:
        s["num_lt_sps"] = b.ue()
        for _ in range(s["num_lt_sps"]):
            b.u(s["poc_bits"])
            s["lt_used"].append(b.u(1))
    s["tmvp"] = b.u(1)
    s["sep"] = sep
    s["chroma"] = 0 if sep else chroma
    size = 1 << ctb
    s["ctbs"] = ((width + size - 1) // size) * ((height + size - 1) // size)
    return s


def hevc_pps(r):
    """PPS fields (after the NAL header, unescaped) up to init_qp_minus26
    and the flags of the slice header before slice_qp_delta."""
    b = Bits(r)
    p = {"id": b.ue(), "sps": b.ue()}
    p["dep"], p["out"] = b.u(1), b.u(1)
    p["extra"] = b.u(3)
    b.u(1)
    p["cabac"] = b.u(1)
    p["l0"], p["l1"] = b.ue(), b.ue()
    p["init_qp"] = 26 + b.se()
    b.u(1)
    b.u(1)
    if b.u(1):
        b.ue()
    b.se()
    b.se()
    b.u(1)
    p["wp"], p["wbp"] = b.u(1), b.u(1)
    b.u(1)
    tiles = b.u(1)
    b.u(1)
    if tiles:
        cols, rows = b.ue(), b.ue()
        if not b.u(1):
            for _ in range(cols + rows):
                b.ue()
        b.u(1)
    b.u(1)
    if b.u(1):
        b.u(1)
        if not b.u(1):
            b.se()
            b.se()
    if b.u(1):
        hevc_scaling_list(b)
    p["lists_mod"] = b.u(1)
    return p


def hevc_pred_weights(b, s, l0, l1, is_b):
    b.ue()
    if s["chroma"]:
        b.se()
    for count in ((l0, l1) if is_b else (l0,)):
        luma = [b.u(1) for _ in range(count + 1)]
        chroma = [b.u(1) for _ in range(count + 1)] if s["chroma"] else [0] * (count + 1)
        for i in range(count + 1):
            if luma[i]:
                b.se()
                b.se()
            if chroma[i]:
                for _ in range(4):
                    b.se()


def hevc_slice_qp(n, spss, ppss):
    """(SliceQpY, "B"|"P"|"I") of an HEVC slice segment NAL, from its header
    up to slice_qp_delta, or None for a dependent slice segment (it keeps
    the QP of the independent one)."""
    nut = (n[0] >> 1) & 0x3F
    b = Bits(unescape(n[2:]))
    first = b.u(1)
    if 16 <= nut <= 23:
        b.u(1)
    p = ppss[b.ue()]
    s = spss[p["sps"]]
    if not first:
        if p["dep"] and b.u(1):
            return None
        b.u(ceil_log2(s["ctbs"]))
    b.u(p["extra"])
    stype = b.ue()
    if p["out"]:
        b.u(1)
    if s["sep"]:
        b.u(2)
    used = 0
    tmvp = 0
    if nut not in (19, 20):
        b.u(s["poc_bits"])
        if not b.u(1):
            used += hevc_st_rps(b, s["num_rps"], s["num_rps"], s["rps"])[1]
        elif s["num_rps"] > 1:
            used += s["rps"][b.u(ceil_log2(s["num_rps"]))][1]
        elif s["num_rps"] == 1:
            used += s["rps"][0][1]
        if s["lt"]:
            lt_sps = b.ue() if s["num_lt_sps"] else 0
            for i in range(lt_sps + b.ue()):
                if i < lt_sps:
                    used += s["lt_used"][b.u(ceil_log2(s["num_lt_sps"]))] if s["num_lt_sps"] > 1 else s["lt_used"][0]
                else:
                    b.u(s["poc_bits"])
                    used += b.u(1)
                if b.u(1):
                    b.ue()
        if s["tmvp"]:
            tmvp = b.u(1)
    if s["sao"]:
        b.u(1)
        if s["chroma"]:
            b.u(1)
    if stype in (0, 1):
        l0, l1 = p["l0"], p["l1"]
        if b.u(1):
            l0 = b.ue()
            if stype == 0:
                l1 = b.ue()
        if p["lists_mod"] and used > 1:
            bits = ceil_log2(used)
            if b.u(1):
                b.p += bits * (l0 + 1)
            if stype == 0 and b.u(1):
                b.p += bits * (l1 + 1)
        if stype == 0:
            b.u(1)
        if p["cabac"]:
            b.u(1)
        if tmvp:
            from_l0 = b.u(1) if stype == 0 else 1
            if (from_l0 and l0 > 0) or (not from_l0 and l1 > 0):
                b.ue()
        if (p["wp"] and stype == 1) or (p["wbp"] and stype == 0):
            hevc_pred_weights(b, s, l0, l1, stype == 0)
        b.ue()
    return p["init_qp"] + b.se(), "BPI"[stype]


HIGH = (100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135)


def analyse(path, codec):
    data = open(path, "rb").read()
    res = {"frames": 0, "profile": None, "level": None, "tier": 0,
           "depth": None, "bytes": len(data), "qp": [], "entropy": set()}
    spss, ppss = {}, {}
    for n in nals(data):
        if len(n) < 2 or (codec != "h264" and len(n) < 3):
            continue
        if codec == "h264":
            t = n[0] & 0x1F
            if t == 7:
                try:
                    sps = h264_sps(unescape(n[1:]))
                    spss[sps["id"]] = sps
                except IndexError:
                    pass
            elif t == 8:
                try:
                    pps = h264_pps(unescape(n[1:]))
                    if pps:
                        ppss[pps["id"]] = pps
                        res["entropy"].add("cabac" if pps["cabac"] else "cavlc")
                except IndexError:
                    pass
            if t in (1, 5):
                try:
                    qp = h264_slice_qp(n, spss, ppss)
                except (IndexError, KeyError):
                    qp = None
                if qp:
                    res["qp"].append(qp)
            if t in (1, 5) and n[1] & 0x80:
                res["frames"] += 1
            elif t == 7 and res["profile"] is None:
                r = unescape(n[1:])
                res["profile"], res["level"] = r[0], r[2]
                res["depth"] = 8
                if r[0] in HIGH:
                    b = Bits(r[3:])
                    b.ue()
                    if b.ue() == 3:
                        b.u(1)
                    res["depth"] = 8 + b.ue()
        else:
            t = (n[0] >> 1) & 0x3F
            if t == 33:
                try:
                    sps = hevc_sps(unescape(n[2:]))
                    spss[sps["id"]] = sps
                except (IndexError, KeyError):
                    pass
            elif t == 34:
                try:
                    pps = hevc_pps(unescape(n[2:]))
                    ppss[pps["id"]] = pps
                except (IndexError, KeyError):
                    pass
            elif t < 32:
                try:
                    qp = hevc_slice_qp(n, spss, ppss)
                except (IndexError, KeyError):
                    qp = None
                if qp:
                    res["qp"].append(qp)
            if t < 32 and n[2] & 0x80:
                res["frames"] += 1
            elif t == 33 and res["profile"] is None:
                r = unescape(n[2:])
                sub = (r[0] >> 1) & 7
                res["tier"] = (r[1] >> 5) & 1
                res["profile"] = r[1] & 0x1F
                res["level"] = r[12]
                if sub == 0:
                    b = Bits(r[13:])
                    b.ue()
                    if b.ue() == 3:
                        b.u(1)
                    b.ue()
                    b.ue()
                    if b.u(1):
                        for _ in range(4):
                            b.ue()
                    res["depth"] = 8 + b.ue()
    return res


def sizes(text, width, height):
    """Read `v4l2-ctl --list-framesizes` text: exit 0 when WxH is allowed."""
    import re
    for m in re.finditer(r"Size: Discrete (\d+)x(\d+)", text):
        if (int(m.group(1)), int(m.group(2))) == (width, height):
            return 0
    for m in re.finditer(r"Size: (?:Stepwise|Continuous) (\d+)x(\d+) - (\d+)x(\d+)(?: with step (\d+)/(\d+)x?(\d+)?)?", text):
        w0, h0, w1, h1 = (int(m.group(i)) for i in range(1, 5))
        if w0 <= width <= w1 and h0 <= height <= h1:
            return 0
    return 1


def qp_summary(qps):
    """"qp=..." fields: min, average and max slice QP over all slices and
    over the P and B slices (rate control acts on those; an I slice sits
    lower by design), qp_inter_at_max=<n>/<m> (n of the m P and B slices
    have the largest P/B slice QP), or qp=none when no slice QP was parsed."""
    if not qps:
        return "qp=none"
    allq = [q for q, _ in qps]
    inter = [q for q, kind in qps if kind != "I"] or allq
    return "qp_min=%d qp_avg=%.1f qp_max=%d qp_inter_min=%d qp_inter_avg=%.1f qp_inter_max=%d qp_inter_at_max=%d/%d slices=%d i_slices=%d" % (
        min(allq), sum(allq) / len(allq), max(allq), min(inter), sum(inter) / len(inter), max(inter),
        inter.count(max(inter)), len(inter), len(qps), sum(1 for _, kind in qps if kind == "I"))


VIDIOC_G_PARM = (3 << 30) | (204 << 16) | (ord("V") << 8) | 21
OUTPUT_MPLANE = 10
CAPTURE_MPLANE = 9


def parm(node):
    """Frame rate the encoder runs at (VIDIOC_G_PARM on the CAPTURE queue,
    the rate its rate control uses; the OUTPUT queue gives the operating
    rate): "fps=N num=A den=B", or "fps=unknown errno=E"."""
    try:
        fd = os.open(node, os.O_RDWR | os.O_NONBLOCK)
    except OSError as exc:
        print("fps=unknown errno=%s" % errno.errorcode.get(exc.errno, exc.errno))
        return 1
    try:
        buf = bytearray(204)
        struct.pack_into("<I", buf, 0, CAPTURE_MPLANE)
        try:
            fcntl.ioctl(fd, VIDIOC_G_PARM, buf, True)
        except OSError as exc:
            print("fps=unknown errno=%s" % errno.errorcode.get(exc.errno, exc.errno))
            return 1
        num, den = struct.unpack_from("<II", buf, 12)
        if not num or not den:
            print("fps=unknown num=%d den=%d" % (num, den))
            return 1
        print("fps=%d num=%d den=%d" % (round(den / num), num, den))
        return 0
    finally:
        os.close(fd)


VIDIOC_ENUM_FRAMEINTERVALS = (3 << 30) | (52 << 16) | (ord("V") << 8) | 75


def intervals(node, fourcc, width, height):
    """Frame rates <node> offers for <fourcc> at <width>x<height>
    (VIDIOC_ENUM_FRAMEINTERVALS): "offered=range:MIN-MAX" for a continuous
    or stepwise interval, "offered=discrete:A,B", or
    "offered=not-enumerated(ERRNO)". Whole frames per second."""
    pix = struct.unpack("<I", fourcc.encode("ascii"))[0]
    try:
        fd = os.open(node, os.O_RDWR | os.O_NONBLOCK)
    except OSError as exc:
        print("offered=not-enumerated(%s)" % errno.errorcode.get(exc.errno, exc.errno))
        return 1
    try:
        rates = []
        for index in range(32):
            buf = bytearray(52)
            struct.pack_into("<IIII", buf, 0, index, pix, width, height)
            try:
                fcntl.ioctl(fd, VIDIOC_ENUM_FRAMEINTERVALS, buf, True)
            except OSError as exc:
                if index == 0:
                    print("offered=not-enumerated(%s)" % errno.errorcode.get(exc.errno, exc.errno))
                    return 1
                break
            kind = struct.unpack_from("<I", buf, 16)[0]
            vals = struct.unpack_from("<6I", buf, 20)
            if kind != 1:
                n_min, d_min, n_max, d_max = vals[:4]
                if not (n_min and d_min and n_max and d_max):
                    print("offered=not-enumerated(EINVAL)")
                    return 1
                # The shortest interval is the highest rate.
                print("offered=range:%d-%d" % (-(-d_max // n_max), d_min // n_min))
                return 0
            if vals[0]:
                rates.append(vals[1] // vals[0])
        print("offered=discrete:%s" % ",".join(str(r) for r in rates))
        return 0
    finally:
        os.close(fd)


# MPLANE encode client, used for a requested frame rate: v4l2-ctl sends
# VIDIOC_S_PARM with the single-plane buffer types, which a multiplanar
# encoder refuses (iris_s_parm), and the rate is per open file, so it must be
# set on the handle that encodes. The sequence is the V4L2 stateful encoder
# one: coded format on CAPTURE, raw format on OUTPUT, crop, controls, frame
# interval, MMAP buffers, STREAMON, V4L2_ENC_CMD_STOP and the LAST buffer.
V4L2_MEMORY_MMAP = 1
V4L2_BUF_FLAG_LAST = 0x00100000
V4L2_CTRL_FLAG_NEXT_CTRL = 0x80000000
V4L2_CTRL_TYPE_CTRL_CLASS = 6
V4L2_SEL_TGT_CROP = 0
V4L2_BUF_TYPE_VIDEO_OUTPUT = 2
V4L2_ENC_CMD_STOP = 1


def _iowr(nr, size):
    return (3 << 30) | (size << 16) | (ord("V") << 8) | nr


def _iow(nr, size):
    return (1 << 30) | (size << 16) | (ord("V") << 8) | nr


class _PlaneM(ctypes.Union):
    _fields_ = [("mem_offset", ctypes.c_uint32), ("userptr", ctypes.c_ulong),
                ("fd", ctypes.c_int32)]


class _Plane(ctypes.Structure):
    _fields_ = [("bytesused", ctypes.c_uint32), ("length", ctypes.c_uint32),
                ("m", _PlaneM), ("data_offset", ctypes.c_uint32),
                ("reserved", ctypes.c_uint32 * 11)]


class _Timeval(ctypes.Structure):
    _fields_ = [("sec", ctypes.c_long), ("usec", ctypes.c_long)]


class _BufM(ctypes.Union):
    _fields_ = [("offset", ctypes.c_uint32), ("userptr", ctypes.c_ulong),
                ("planes", ctypes.POINTER(_Plane)), ("fd", ctypes.c_int32)]


class _Buffer(ctypes.Structure):
    _fields_ = [("index", ctypes.c_uint32), ("type", ctypes.c_uint32),
                ("bytesused", ctypes.c_uint32), ("flags", ctypes.c_uint32),
                ("field", ctypes.c_uint32), ("timestamp", _Timeval),
                ("timecode", ctypes.c_uint32 * 4), ("sequence", ctypes.c_uint32),
                ("memory", ctypes.c_uint32), ("m", _BufM),
                ("length", ctypes.c_uint32), ("reserved2", ctypes.c_uint32),
                ("request_fd", ctypes.c_int32)]


class _PlanePixFmt(ctypes.Structure):
    _fields_ = [("sizeimage", ctypes.c_uint32), ("bytesperline", ctypes.c_uint32),
                ("reserved", ctypes.c_uint16 * 6)]


class _PixMp(ctypes.Structure):
    _fields_ = [("width", ctypes.c_uint32), ("height", ctypes.c_uint32),
                ("pixelformat", ctypes.c_uint32), ("field", ctypes.c_uint32),
                ("colorspace", ctypes.c_uint32), ("plane_fmt", _PlanePixFmt * 8),
                ("num_planes", ctypes.c_uint8), ("flags", ctypes.c_uint8),
                ("ycbcr_enc", ctypes.c_uint8), ("quantization", ctypes.c_uint8),
                ("xfer_func", ctypes.c_uint8), ("reserved", ctypes.c_uint8 * 7)]


class _FmtU(ctypes.Union):
    # The kernel union holds struct v4l2_window, whose pointers give it
    # pointer alignment.
    _fields_ = [("pix_mp", _PixMp), ("raw", ctypes.c_uint8 * 200),
                ("align", ctypes.c_void_p)]


class _Format(ctypes.Structure):
    _fields_ = [("type", ctypes.c_uint32), ("fmt", _FmtU)]


VIDIOC_G_FMT = _iowr(4, ctypes.sizeof(_Format))
VIDIOC_S_FMT = _iowr(5, ctypes.sizeof(_Format))
VIDIOC_QUERYBUF = _iowr(9, ctypes.sizeof(_Buffer))
VIDIOC_QBUF = _iowr(15, ctypes.sizeof(_Buffer))
VIDIOC_DQBUF = _iowr(17, ctypes.sizeof(_Buffer))
VIDIOC_STREAMON = _iow(18, 4)
VIDIOC_STREAMOFF = _iow(19, 4)
VIDIOC_S_PARM = _iowr(22, 204)
VIDIOC_G_CTRL = _iowr(27, 8)
VIDIOC_S_CTRL = _iowr(28, 8)
VIDIOC_QUERYCTRL = _iowr(36, 68)
VIDIOC_ENCODER_CMD = _iowr(77, 40)
VIDIOC_S_SELECTION = _iowr(95, 64)
VIDIOC_REQBUFS_ENC = _iowr(8, 20)


def _errname(exc):
    return errno.errorcode.get(exc.errno, str(exc.errno))


def ctrl_var(name):
    """A control name the way v4l2-ctl spells it (name2var)."""
    out, gap = "", False
    for ch in name:
        if ch.isalnum():
            if gap:
                out += "_"
            gap = False
            out += ch.lower()
        elif out:
            gap = True
    return out


def ctrl_ids(fd):
    """Map of v4l2-ctl control names to control ids (VIDIOC_QUERYCTRL)."""
    ids, cid = {}, 0
    while True:
        buf = bytearray(68)
        struct.pack_into("<I", buf, 0, cid | V4L2_CTRL_FLAG_NEXT_CTRL)
        try:
            fcntl.ioctl(fd, VIDIOC_QUERYCTRL, buf, True)
        except OSError:
            return ids
        cid, ctype = struct.unpack_from("<II", buf, 0)
        if ctype != V4L2_CTRL_TYPE_CTRL_CLASS:
            ids[ctrl_var(buf[8:40].split(b"\0")[0].decode("ascii", "replace"))] = cid


class EncodeError(Exception):
    pass


def _ioctl(fd, req, arg, what):
    try:
        fcntl.ioctl(fd, req, arg, True)
    except OSError as exc:
        raise EncodeError("%s failed: %s" % (what, _errname(exc)))


def _set_rate(fd, qtype, fps, what):
    buf = bytearray(204)
    struct.pack_into("<IIIII", buf, 0, qtype, 0, 0, 1, fps)
    _ioctl(fd, VIDIOC_S_PARM, buf, "VIDIOC_S_PARM %s %d fps" % (what, fps))
    num, den = struct.unpack_from("<II", buf, 12)
    got = round(den / num) if num else 0
    print("VIDIOC_S_PARM %s: %s set to %d fps (timeperframe %d/%d)" % (
        "OUTPUT_MPLANE" if qtype == OUTPUT_MPLANE else "CAPTURE_MPLANE", what, got, num, den))
    return got


def _buffers(fd, qtype, count):
    req = bytearray(20)
    struct.pack_into("<III", req, 0, count, qtype, V4L2_MEMORY_MMAP)
    _ioctl(fd, VIDIOC_REQBUFS_ENC, req, "VIDIOC_REQBUFS type %d" % qtype)
    bufs = []
    for index in range(struct.unpack_from("<I", req, 0)[0]):
        planes = (_Plane * 1)()
        vb = _Buffer(index=index, type=qtype, memory=V4L2_MEMORY_MMAP, length=1)
        vb.m.planes = planes
        _ioctl(fd, VIDIOC_QUERYBUF, vb, "VIDIOC_QUERYBUF type %d index %d" % (qtype, index))
        mem = mmap.mmap(fd, planes[0].length, mmap.MAP_SHARED,
                        mmap.PROT_READ | mmap.PROT_WRITE, offset=planes[0].m.mem_offset)
        bufs.append((vb, planes, mem))
    if not bufs:
        raise EncodeError("VIDIOC_REQBUFS type %d gave no buffers" % qtype)
    return bufs


def _qbuf(fd, entry, used=0):
    vb, planes, _mem = entry
    planes[0].bytesused = used
    vb.m.planes = planes
    _ioctl(fd, VIDIOC_QBUF, vb, "VIDIOC_QBUF type %d index %d" % (vb.type, vb.index))


def _dqbuf(fd, qtype):
    planes = (_Plane * 1)()
    vb = _Buffer(type=qtype, memory=V4L2_MEMORY_MMAP, length=1)
    vb.m.planes = planes
    try:
        fcntl.ioctl(fd, VIDIOC_DQBUF, vb, True)
    except OSError as exc:
        if exc.errno in (errno.EAGAIN, errno.EPIPE):
            return None, exc.errno
        raise EncodeError("VIDIOC_DQBUF type %d failed: %s" % (qtype, _errname(exc)))
    return (vb, planes), 0


def encode(args):
    """encode <node> <raw> <coded> <W> <H> <in> <out> <frames> <fps>
    <set-ctrl> <get-ctrl>: encode <frames> packed frames of <in> at <fps>
    set on this handle, write the stream to <out> and print the controls
    read back as "name: value", like v4l2-ctl --get-ctrl."""
    node, raw, coded = args[0], args[1], args[2]
    width, height, path_in, path_out = int(args[3]), int(args[4]), args[5], args[6]
    frames, fps, set_ctrl, get_ctrl = int(args[7]), int(args[8]), args[9], args[10]
    bps = 2 if raw == "P010" else 1
    try:
        fd = os.open(node, os.O_RDWR | os.O_NONBLOCK)
    except OSError as exc:
        print("encode failed: open %s: %s" % (node, _errname(exc)))
        return 1
    try:
        cap = _Format(type=CAPTURE_MPLANE)
        cap.fmt.pix_mp.width, cap.fmt.pix_mp.height = width, height
        cap.fmt.pix_mp.pixelformat = struct.unpack("<I", coded.encode("ascii"))[0]
        cap.fmt.pix_mp.num_planes = 1
        _ioctl(fd, VIDIOC_S_FMT, cap, "VIDIOC_S_FMT CAPTURE_MPLANE %s" % coded)
        out = _Format(type=OUTPUT_MPLANE)
        out.fmt.pix_mp.width, out.fmt.pix_mp.height = width, height
        out.fmt.pix_mp.pixelformat = struct.unpack("<I", raw.encode("ascii"))[0]
        out.fmt.pix_mp.num_planes = 1
        _ioctl(fd, VIDIOC_S_FMT, out, "VIDIOC_S_FMT OUTPUT_MPLANE %s" % raw)
        stride = out.fmt.pix_mp.plane_fmt[0].bytesperline
        lines = out.fmt.pix_mp.height
        print("OUTPUT format %dx%d %s bytesperline=%d sizeimage=%d" % (
            out.fmt.pix_mp.width, lines, raw, stride, out.fmt.pix_mp.plane_fmt[0].sizeimage))
        if stride < width * bps or lines < height:
            raise EncodeError("OUTPUT format %dx%d bytesperline %d cannot hold %dx%d %s" % (
                out.fmt.pix_mp.width, lines, stride, width, height, raw))
        sel = bytearray(64)
        # The selection API takes the single-plane type; iris_venc_s_selection
        # accepts only V4L2_BUF_TYPE_VIDEO_OUTPUT.
        struct.pack_into("<IIIiiII", sel, 0, V4L2_BUF_TYPE_VIDEO_OUTPUT, V4L2_SEL_TGT_CROP, 0,
                         0, 0, width, height)
        _ioctl(fd, VIDIOC_S_SELECTION, sel, "VIDIOC_S_SELECTION crop %dx%d" % (width, height))
        ids = ctrl_ids(fd)
        for item in [c for c in set_ctrl.split(",") if c]:
            name, value = item.split("=", 1)
            if name not in ids:
                raise EncodeError("control %s is not registered" % name)
            ctl = bytearray(8)
            struct.pack_into("<Ii", ctl, 0, ids[name], int(value))
            _ioctl(fd, VIDIOC_S_CTRL, ctl, "VIDIOC_S_CTRL %s=%s" % (name, value))
        rate = _set_rate(fd, CAPTURE_MPLANE, fps, "frame rate")
        oprate = _set_rate(fd, OUTPUT_MPLANE, fps, "operating rate")
        for name in [c for c in get_ctrl.split(",") if c]:
            if name in ids:
                ctl = bytearray(8)
                struct.pack_into("<I", ctl, 0, ids[name])
                _ioctl(fd, VIDIOC_G_CTRL, ctl, "VIDIOC_G_CTRL %s" % name)
                print("%s: %d" % (name, struct.unpack_from("<i", ctl, 4)[0]))
        if rate != fps or oprate != fps:
            raise EncodeError("the encoder kept %d fps frame rate and %d fps operating rate, %d requested" % (
                rate, oprate, fps))
        obufs = _buffers(fd, OUTPUT_MPLANE, 4)
        cbufs = _buffers(fd, CAPTURE_MPLANE, 4)
        for entry in cbufs:
            _qbuf(fd, entry)
        frame = width * height * 3 // 2 * bps
        src = open(path_in, "rb")
        dst = open(path_out, "wb")
        for qtype in (OUTPUT_MPLANE, CAPTURE_MPLANE):
            _ioctl(fd, VIDIOC_STREAMON, struct.pack("<I", qtype), "VIDIOC_STREAMON type %d" % qtype)
        free, sent, done, stopped = list(obufs), 0, False, False
        poller = select.poll()
        poller.register(fd, select.POLLIN | select.POLLOUT | select.POLLERR)
        while not done:
            while free and sent < frames:
                entry = free.pop(0)
                data = src.read(frame)
                if len(data) < frame:
                    raise EncodeError("%s holds %d frames, %d requested" % (path_in, sent, frames))
                mem = entry[2]
                mem.seek(0)
                for row in range(height):
                    mem[row * stride:row * stride + width * bps] = data[row * width * bps:(row + 1) * width * bps]
                base, off = stride * lines, width * height * bps
                for row in range(height // 2):
                    mem[base + row * stride:base + row * stride + width * bps] = \
                        data[off + row * width * bps:off + (row + 1) * width * bps]
                _qbuf(fd, entry, min(len(mem), stride * lines * 3 // 2))
                sent += 1
            if sent == frames and not stopped:
                stop = bytearray(40)
                struct.pack_into("<I", stop, 0, V4L2_ENC_CMD_STOP)
                _ioctl(fd, VIDIOC_ENCODER_CMD, stop, "VIDIOC_ENCODER_CMD STOP")
                stopped = True
            if not poller.poll(10000):
                raise EncodeError("no buffer ready for 10 s after %d of %d frames" % (sent, frames))
            got, _err = _dqbuf(fd, OUTPUT_MPLANE)
            if got:
                free.append(obufs[got[0].index])
            got, err = _dqbuf(fd, CAPTURE_MPLANE)
            if err == errno.EPIPE:
                done = True
            elif got:
                vb, planes = got
                mem = cbufs[vb.index][2]
                start = planes[0].data_offset
                dst.write(mem[start:planes[0].bytesused])
                if vb.flags & V4L2_BUF_FLAG_LAST:
                    done = True
                else:
                    _qbuf(fd, cbufs[vb.index])
        for qtype in (OUTPUT_MPLANE, CAPTURE_MPLANE):
            _ioctl(fd, VIDIOC_STREAMOFF, struct.pack("<I", qtype), "VIDIOC_STREAMOFF type %d" % qtype)
        dst.close()
        src.close()
        print("encoded %d frames at %d fps to %s" % (sent, rate, path_out))
        return 0
    except EncodeError as exc:
        print("encode failed: %s" % exc)
        return 1
    except OSError as exc:
        print("encode failed: %s: %s" % (exc.filename or "system call", _errname(exc)))
        return 1
    finally:
        os.close(fd)


def main(argv):
    cmd = argv[1]
    if cmd == "gen":
        gen(argv[2], int(argv[3]), int(argv[4]), int(argv[5]), argv[6])
    elif cmd == "probe":
        r = analyse(argv[2], argv[3])
        # entropy: the H.264 PPS entropy_coding_mode_flag values seen
        # (cabac, cavlc, both joined by "+"), "none" for HEVC or no PPS.
        print("frames=%d profile=%s level=%s tier=%d depth=%s bytes=%d %s entropy=%s" % (
            r["frames"], r["profile"], r["level"], r["tier"], r["depth"], r["bytes"],
            qp_summary(r["qp"]), "+".join(sorted(r["entropy"])) or "none"))
    elif cmd == "sizes":
        return sizes(open(argv[2]).read(), int(argv[3]), int(argv[4]))
    elif cmd == "parm":
        return parm(argv[2])
    elif cmd == "intervals":
        return intervals(argv[2], argv[3], int(argv[4]), int(argv[5]))
    elif cmd == "encode":
        return encode(argv[2:13])
    else:
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
