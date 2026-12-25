#!/usr/bin/env python3
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
"""Error-resilience helpers for the V4L2 encoder suites, stdlib only.

  ctrl-nodes ID [ID...]          /dev/video nodes that are encoders (expose
                                 the BITRATE control) and answer VIDIOC_QUERYCTRL
                                 for every ID (decimal or 0x hex). One line per
                                 node: NODE ID=min..max,def ...  Exit 1 when none.
  yuv OUT W H FRAMES             deterministic moving NV12 test pattern
  nal FILE avc|hevc [--tail-from N --tail-out F]
                                 Annex B analysis, key=value lines on stdout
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


def cmd_selftest(args):
    print("queryctrl_size=%d request=0x%08x" % (QC_SIZE, VIDIOC_QUERYCTRL))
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
    cmds = {"ctrl-nodes": cmd_ctrl_nodes, "selftest": cmd_selftest, "yuv": cmd_yuv, "nal": cmd_nal, "psnr": cmd_psnr}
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
