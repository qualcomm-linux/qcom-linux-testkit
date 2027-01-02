#!/usr/bin/env python3
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
"""Error-resilience helpers for the V4L2 encoder suites, stdlib only.

  ctrl-nodes ID [ID...]          /dev/video nodes that are encoders (expose
                                 the BITRATE control) and answer VIDIOC_QUERYCTRL
                                 for every ID (decimal or 0x hex). One line per
                                 node: NODE ID=min..max,def ...  Exit 1 when none.
  menu NODE ID                   VIDIOC_QUERYMENU over the control's min..max:
                                 one "index name" line per offered item.
                                 Exit 1 when the control cannot be queried.
  yuv OUT W H FRAMES             deterministic moving NV12 test pattern
  nal FILE avc|hevc [--tail-from N --tail-out F]
                                 Annex B analysis, key=value lines on stdout
  ltr FILE avc|hevc              SPS reference capacity and long-term syntax
                                 from the SPS, PPS and slice headers:
                                 ref_capacity (AVC max_num_ref_frames, HEVC
                                 sps_max_dec_pic_buffering_minus1), lt_present
                                 (HEVC long_term_ref_pics_present_flag),
                                 lt_marks (AVC pictures' MMCO 3/6 and IDR
                                 long_term_reference_flag), lt_uses (pictures
                                 that reference a long-term picture), pictures,
                                 errors. Exit 1 when a header cannot be parsed.
  psnr REF TEST W H LASTN        luma PSNR of the last LASTN NV12 frames
"""
import fcntl, glob, math, os, struct, sys

CODEC_BASE = 0x00990900
BITRATE = CODEC_BASE + 207


# struct v4l2_queryctrl: id, type, name[32], min, max, step, def, flags, res[2]
QC_FMT = "=II32siiiiI2I"
QC_SIZE = struct.calcsize(QC_FMT)
VIDIOC_QUERYCTRL = (3 << 30) | (QC_SIZE << 16) | (ord("V") << 8) | 36


def queryctrl(fd, cid, node="?"):
    buf = bytearray(struct.pack(QC_FMT, cid, 0, b"", 0, 0, 0, 0, 0, 0, 0))
    try:
        fcntl.ioctl(fd, VIDIOC_QUERYCTRL, buf)
    except OSError as e:
        sys.stderr.write("%s: VIDIOC_QUERYCTRL 0x%x failed: errno %s (%s)\n"
                         % (node, cid, e.errno, os.strerror(e.errno or 0)))
        return None
    f = struct.unpack(QC_FMT, bytes(buf))
    if f[7] & 0x0001:  # V4L2_CTRL_FLAG_DISABLED
        sys.stderr.write("%s: control 0x%x is disabled\n" % (node, cid))
        return None
    return f[3], f[4], f[6]


# struct v4l2_querymenu: id, index, name[32] (union with __s64 value), reserved
QM_FMT = "=II32sI"
QM_SIZE = struct.calcsize(QM_FMT)
VIDIOC_QUERYMENU = (3 << 30) | (QM_SIZE << 16) | (ord("V") << 8) | 37


def cmd_menu(args):
    node, cid = args[0], int(args[1], 0)
    try:
        fd = os.open(node, os.O_RDWR | os.O_NONBLOCK)
    except OSError as e:
        sys.stderr.write("%s: open failed: %s\n" % (node, os.strerror(e.errno or 0)))
        return 1
    try:
        q = queryctrl(fd, cid, node)
        if q is None:
            return 1
        for idx in range(q[0], q[1] + 1):
            buf = bytearray(struct.pack(QM_FMT, cid, idx, b"", 0))
            try:
                fcntl.ioctl(fd, VIDIOC_QUERYMENU, buf)
            except OSError:
                continue  # index skipped by the driver's menu mask
            name = struct.unpack(QM_FMT, bytes(buf))[2].split(b"\0", 1)[0]
            print(idx, name.decode("ascii", "replace").replace(" ", "_"))
    finally:
        os.close(fd)
    return 0


def cmd_selftest(args):
    print("queryctrl_size=%d request=0x%08x" % (QC_SIZE, VIDIOC_QUERYCTRL))
    print("querymenu_size=%d request=0x%08x" % (QM_SIZE, VIDIOC_QUERYMENU))
    return 0


def cmd_ctrl_nodes(args):
    ids = [int(a, 0) for a in args]
    found = 0
    for node in sorted(glob.glob("/dev/video*")):
        try:
            fd = os.open(node, os.O_RDWR | os.O_NONBLOCK)
        except OSError:
            continue
        try:
            if queryctrl(fd, BITRATE, node) is None:
                continue
            parts = []
            for cid in ids:
                q = queryctrl(fd, cid, node)
                if q is None:
                    break
                parts.append("0x%x=%d..%d,%d" % (cid, q[0], q[1], q[2]))
            else:
                print(node, " ".join(parts))
                found += 1
        finally:
            os.close(fd)
    return 0 if found else 1


def cmd_yuv(args):
    out, w, h, n = args[0], int(args[1]), int(args[2]), int(args[3])
    line = bytes(((c * 2) // 3 + ((c >> 4) & 1) * 40) & 0xFF for c in range(w))
    uvrow = bytes((96 + (k // 2) % 64) if k % 2 == 0 else (128 + (k // 2) % 64)
                  for k in range(w))
    with open(out, "wb") as f:
        for i in range(n):
            for r in range(h):
                shift = (r * 3 + i * 5) & 0xFF
                table = bytes((v + shift) & 0xFF for v in range(256))
                f.write(line.translate(table))
            for r in range(h // 2):
                table = bytes((v + i + r) & 0xFF for v in range(256))
                f.write(uvrow.translate(table))
    return 0


def nals(data):
    """Yield (offset_of_start_code, payload_offset, end_offset)."""
    pos, n, starts = 0, len(data), []
    while True:
        i = data.find(b"\x00\x00\x01", pos)
        if i < 0:
            break
        s = i - 1 if i > 0 and data[i - 1] == 0 else i
        starts.append((s, i + 3))
        pos = i + 3
    for k, (s, p) in enumerate(starts):
        e = starts[k + 1][0] if k + 1 < len(starts) else n
        yield s, p, e


def ue(data, bit):
    zeros = 0
    while bit < len(data) * 8 and not (data[bit >> 3] >> (7 - (bit & 7))) & 1:
        zeros += 1
        bit += 1
    bit += 1
    val = 0
    for _ in range(zeros):
        val = (val << 1) | ((data[bit >> 3] >> (7 - (bit & 7))) & 1 if bit >> 3 < len(data) else 0)
        bit += 1
    return (1 << zeros) - 1 + val, bit


def analyse(data, codec):
    frames = []  # dicts: slices, bytes, idr, start, sizes
    param = []
    for s, p, e in nals(data):
        if p >= len(data):
            continue
        hdr = data[p]
        if codec == "avc":
            t = hdr & 0x1F
            vcl = t in (1, 5)
            idr = t == 5
            ps = t in (7, 8)
            body = data[p + 1:p + 6]
            new = vcl and ue(body, 0)[0] == 0
        else:
            t = (hdr >> 1) & 0x3F
            vcl = t < 32 and (t <= 9 or 16 <= t <= 21)
            idr = t in (19, 20)
            ps = t in (32, 33, 34)
            new = vcl and len(data) > p + 2 and bool(data[p + 2] & 0x80)
        if ps:
            param.append((s, e))
        if not vcl:
            continue
        size = e - p
        if new or not frames:
            frames.append({"slices": 0, "bytes": 0, "idr": idr, "start": s, "sizes": []})
        fr = frames[-1]
        fr["slices"] += 1
        fr["bytes"] += size
        fr["sizes"].append(size)
    return frames, param


def cmd_nal(args):
    path, codec = args[0], args[1]
    tail_from = tail_out = None
    i = 2
    while i < len(args):
        if args[i] == "--tail-from":
            tail_from = int(args[i + 1])
        elif args[i] == "--tail-out":
            tail_out = args[i + 1]
        i += 2
    with open(path, "rb") as f:
        data = f.read()
    frames, param = analyse(data, codec)
    print("frames=%d" % len(frames))
    if not frames:
        return 1
    sl = [x["slices"] for x in frames]
    print("slices_min=%d" % min(sl))
    print("slices_max=%d" % max(sl))
    print("slices_per_frame=%s" % ",".join(str(x) for x in sl[:64]))
    print("max_slice_bytes=%d" % max(max(x["sizes"]) for x in frames))
    print("frame_bytes_min=%d" % min(x["bytes"] for x in frames))
    print("idr_frames=%s" % ",".join(str(k) for k, x in enumerate(frames) if x["idr"]))
    print("param_sets=%d" % len(param))
    if tail_from is not None and tail_out and 0 < tail_from < len(frames):
        with open(tail_out, "wb") as o:
            for s, e in param:
                o.write(data[s:e])
            o.write(data[frames[tail_from]["start"]:])
        print("tail_written=%s" % tail_out)
    return 0


class Bits:
    """MSB-first reader over an RBSP (emulation prevention bytes removed)."""

    def __init__(self, raw):
        out, zeros = bytearray(), 0
        for b in raw:
            if zeros >= 2 and b == 3:
                zeros = 0
                continue
            out.append(b)
            zeros = zeros + 1 if b == 0 else 0
        self.d, self.p = bytes(out), 0

    def u(self, n):
        v = 0
        for _ in range(n):
            if self.p >> 3 >= len(self.d):
                raise ValueError("header runs past the NAL end")
            v = (v << 1) | ((self.d[self.p >> 3] >> (7 - (self.p & 7))) & 1)
            self.p += 1
        return v

    def ue(self):
        z = 0
        while not self.u(1):
            z += 1
            if z > 31:
                raise ValueError("bad Exp-Golomb code")
        return (1 << z) - 1 + self.u(z)

    def se(self):
        k = self.ue()
        return (k + 1) // 2 if k & 1 else -(k // 2)


def ceil_log2(n):
    return max(0, (n - 1).bit_length())


def avc_scaling(b, n):
    last = nxt = 8
    for _ in range(n):
        if nxt:
            nxt = (last + b.se() + 256) % 256
        last = nxt or last


def avc_sps(b):
    s = {}
    prof = b.u(8)
    b.u(16)
    sid = b.ue()
    s["cfi"], s["sep"] = 1, 0
    if prof in (100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135):
        s["cfi"] = b.ue()
        if s["cfi"] == 3:
            s["sep"] = b.u(1)
        b.ue()
        b.ue()
        b.u(1)
        if b.u(1):
            for i in range(12 if s["cfi"] == 3 else 8):
                if b.u(1):
                    avc_scaling(b, 16 if i < 6 else 64)
    s["fn_bits"] = b.ue() + 4
    s["poc"] = b.ue()
    if s["poc"] == 0:
        s["poc_bits"] = b.ue() + 4
    elif s["poc"] == 1:
        s["dpaz"] = b.u(1)
        b.se()
        b.se()
        for _ in range(b.ue()):
            b.se()
    s["refs"] = b.ue()
    b.u(1)
    b.ue()
    b.ue()
    s["frame_only"] = b.u(1)
    return sid, s


def avc_pps(b):
    pid, p = b.ue(), {}
    p["sps"] = b.ue()
    p["cabac"] = b.u(1)
    p["bfpo"] = b.u(1)
    if b.ue():
        raise ValueError("slice groups (FMO) are not supported")
    p["l0"], p["l1"] = b.ue() + 1, b.ue() + 1
    p["wp"], p["wbp"] = b.u(1), b.u(2)
    p["qp"] = 26 + b.se()
    b.se()
    b.se()
    p["dbf"] = b.u(1)
    b.u(1)
    p["rpc"] = b.u(1)
    return pid, p


def avc_slice(b, nal_type, ref_idc, spss, ppss, res):
    first = b.ue() == 0
    st = b.ue() % 5
    p = ppss[b.ue()]
    s = spss[p["sps"]]
    if s["sep"]:
        b.u(2)
    b.u(s["fn_bits"])
    field = 0
    if not s["frame_only"]:
        field = b.u(1)
        if field:
            b.u(1)
    if nal_type == 5:
        b.ue()
    if s["poc"] == 0:
        b.u(s["poc_bits"])
        if p["bfpo"] and not field:
            b.se()
    if s["poc"] == 1 and not s["dpaz"]:
        b.se()
        if p["bfpo"] and not field:
            b.se()
    if p["rpc"]:
        b.ue()
    if st == 1:
        b.u(1)
    l0, l1 = p["l0"], p["l1"]
    if st in (0, 1, 3) and b.u(1):
        l0 = b.ue() + 1
        if st == 1:
            l1 = b.ue() + 1
    uses = 0
    for lst in ((0,) if st in (0, 3) else (0, 1) if st == 1 else ()):
        if b.u(1):
            while True:
                idc = b.ue()
                if idc == 3:
                    break
                b.ue()
                uses += idc == 2
    if (p["wp"] and st in (0, 3)) or (p["wbp"] == 1 and st == 1):
        chroma = 0 if s["sep"] else s["cfi"]
        b.ue()
        if chroma:
            b.ue()
        for n in ((l0,) if st != 1 else (l0, l1)):
            for _ in range(n):
                if b.u(1):
                    b.se()
                    b.se()
                if chroma and b.u(1):
                    for _ in range(4):
                        b.se()
    marks = 0
    if ref_idc:
        if nal_type == 5:
            b.u(1)
            marks += b.u(1)
        elif b.u(1):
            while True:
                op = b.ue()
                if op == 0:
                    break
                if op in (1, 3):
                    b.ue()
                if op == 2:
                    b.ue()
                if op in (3, 6):
                    b.ue()
                    marks += 1
                if op == 4:
                    b.ue()
    # The fields after the marking have small ranges: a header read that lost
    # sync shows up here instead of as invented long-term syntax.
    if p["cabac"] and st not in (2, 4) and b.ue() > 2:
        raise ValueError("cabac_init_idc out of range")
    qp = p["qp"] + b.se()
    if st in (3, 4):
        if st == 3:
            b.u(1)
        b.se()
    if p["dbf"]:
        idc = b.ue()
        if idc > 2 or (idc != 1 and not (-6 <= b.se() <= 6 and -6 <= b.se() <= 6)):
            raise ValueError("deblocking fields out of range")
    if not -36 <= qp <= 51:
        raise ValueError("slice QP %d out of range" % qp)
    if first:
        res["pictures"] += 1
        res["lt_marks"] += marks
        res["lt_uses"] += uses > 0


def hevc_ptl(b, sub):
    b.u(8)
    b.u(32)
    b.u(48)
    b.u(8)
    flags = [(b.u(1), b.u(1)) for _ in range(sub)]
    if sub:
        b.u(2 * (8 - sub))
    for prof, lev in flags:
        if prof:
            b.u(88)
        if lev:
            b.u(8)


def hevc_st_rps(b, idx, num, counts):
    if idx and b.u(1):
        ref = idx - (b.ue() + 1 if idx == num else 1)
        b.u(1)
        b.ue()
        n = 0
        for _ in range(counts[ref] + 1):
            used = b.u(1)
            n += used or b.u(1)
        return n
    neg, pos = b.ue(), b.ue()
    for _ in range(neg + pos):
        b.ue()
        b.u(1)
    return neg + pos


def hevc_sps(b):
    s = {}
    b.u(4)
    sub = b.u(3)
    b.u(1)
    hevc_ptl(b, sub)
    sid = b.ue()
    s["sep"] = 0
    if b.ue() == 3:
        s["sep"] = b.u(1)
    b.ue()
    b.ue()
    if b.u(1):
        for _ in range(4):
            b.ue()
    b.ue()
    b.ue()
    s["poc_bits"] = b.ue() + 4
    dpb = []
    for _ in range(0 if b.u(1) else sub, sub + 1):
        dpb.append(b.ue())
        b.ue()
        b.ue()
    s["refs"] = max(dpb)
    b.ue()
    b.ue()
    for _ in range(4):
        b.ue()
    if b.u(1) and b.u(1):
        for size in range(4):
            for _ in range(0, 6, 3 if size == 3 else 1):
                if not b.u(1):
                    b.ue()
                else:
                    if size > 1:
                        b.se()
                    for _ in range(min(64, 1 << (4 + (size << 1)))):
                        b.se()
    b.u(2)
    if b.u(1):
        b.u(8)
        b.ue()
        b.ue()
        b.u(1)
    s["nst"] = b.ue()
    s["st"] = []
    for i in range(s["nst"]):
        s["st"].append(hevc_st_rps(b, i, s["nst"], s["st"]))
    s["ltp"] = b.u(1)
    s["nlt"] = 0
    if s["ltp"]:
        s["nlt"] = b.ue()
        for _ in range(s["nlt"]):
            b.u(s["poc_bits"] + 1)
    return sid, s


def hevc_pps(b):
    pid, p = b.ue(), {}
    p["sps"] = b.ue()
    p["dep"], p["out"], p["extra"] = b.u(1), b.u(1), b.u(3)
    return pid, p


def hevc_slice(b, nal_type, spss, ppss, res):
    if not b.u(1):
        return
    if 16 <= nal_type <= 23:
        b.u(1)
    p = ppss[b.ue()]
    s = spss[p["sps"]]
    b.u(p["extra"])
    b.ue()
    if p["out"]:
        b.u(1)
    if s["sep"]:
        b.u(2)
    uses = 0
    if nal_type not in (19, 20):
        b.u(s["poc_bits"])
        if not b.u(1):
            hevc_st_rps(b, s["nst"], s["nst"], s["st"])
        elif s["nst"] > 1:
            b.u(ceil_log2(s["nst"]))
        if s["ltp"]:
            n_sps = b.ue() if s["nlt"] else 0
            n_pics = b.ue()
            if n_sps > s["nlt"] or n_sps + n_pics > 16:
                raise ValueError("long-term picture counts out of range")
            uses = n_sps + n_pics
    res["pictures"] += 1
    res["lt_uses"] += uses > 0


def ltr_syntax(data, codec):
    """Reference capacity and long-term syntax per picture of an Annex B stream."""
    res = {"pictures": 0, "lt_marks": 0, "lt_uses": 0, "ref_capacity": -1, "lt_present": 0, "errors": 0}
    spss, ppss = {}, {}
    for _, p, e in nals(data):
        if p >= e:
            continue
        try:
            if codec == "avc":
                t, ref_idc = data[p] & 0x1F, (data[p] >> 5) & 3
                b = Bits(data[p + 1:e])
                if t == 7:
                    k, v = avc_sps(b)
                    spss[k] = v
                    res["ref_capacity"] = max(res["ref_capacity"], v["refs"])
                elif t == 8:
                    k, v = avc_pps(b)
                    ppss[k] = v
                elif t in (1, 5):
                    avc_slice(b, t, ref_idc, spss, ppss, res)
            else:
                t = (data[p] >> 1) & 0x3F
                b = Bits(data[p + 2:e])
                if t == 33:
                    k, v = hevc_sps(b)
                    spss[k] = v
                    res["ref_capacity"] = max(res["ref_capacity"], v["refs"])
                    res["lt_present"] |= v["ltp"]
                elif t == 34:
                    k, v = hevc_pps(b)
                    ppss[k] = v
                elif t <= 9 or 16 <= t <= 21:
                    hevc_slice(b, t, spss, ppss, res)
        except (KeyError, ValueError, IndexError):
            res["errors"] += 1
    if codec == "avc":
        res["lt_present"] = int(res["lt_marks"] > 0)
    return res


def cmd_ltr(args):
    with open(args[0], "rb") as f:
        res = ltr_syntax(f.read(), args[1])
    for k in ("ref_capacity", "lt_present", "lt_marks", "lt_uses", "pictures", "errors"):
        print("%s=%d" % (k, res[k]))
    return 0 if res["pictures"] and res["ref_capacity"] >= 0 and not res["errors"] else 1


def cmd_psnr(args):
    ref, test, w, h, last = args[0], args[1], int(args[2]), int(args[3]), int(args[4])
    fsz = w * h * 3 // 2
    rs, ts = os.path.getsize(ref) // fsz, os.path.getsize(test) // fsz
    n = min(last, rs, ts)
    if n < 1:
        print("psnr_frames=0")
        return 1
    worst = None
    with open(ref, "rb") as fr, open(test, "rb") as ft:
        for k in range(n):
            fr.seek((rs - n + k) * fsz)
            ft.seek((ts - n + k) * fsz)
            a, b = fr.read(w * h), ft.read(w * h)
            err = sum((x - y) ** 2 for x, y in zip(a[::5], b[::5]))
            cnt = len(a[::5])
            p = 99.0 if err == 0 else 10 * math.log10(255.0 * 255.0 * cnt / err)
            worst = p if worst is None else min(worst, p)
            print("psnr_frame_%d=%.2f" % (k, p))
    print("psnr_frames=%d" % n)
    print("psnr_min=%.2f" % worst)
    return 0


def main(argv):
    if len(argv) < 2 or argv[1] in ("-h", "--help"):
        print(__doc__)
        return 0 if len(argv) >= 2 else 2
    cmds = {"ctrl-nodes": cmd_ctrl_nodes, "menu": cmd_menu, "selftest": cmd_selftest, "yuv": cmd_yuv, "nal": cmd_nal, "ltr": cmd_ltr, "psnr": cmd_psnr}
    if argv[1] not in cmds:
        print("unknown command %s" % argv[1], file=sys.stderr)
        return 2
    try:
        return cmds[argv[1]](argv[2:])
    except (IndexError, ValueError) as exc:
        print("bad arguments: %s" % exc, file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
