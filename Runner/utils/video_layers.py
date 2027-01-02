#!/usr/bin/env python3
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

"""Helpers for the V4L2 encoder temporal-layer (hierarchical-P) suites.

Sub-commands: gen-yuv, caps, level, mkcfg, nals, timed.  See each --help.
Exit codes: 0 ok, 1 verdict failure, 2 usage or input error, 3 unsupported.
"""

import argparse
import fcntl
import json
import os
import struct
import subprocess
import sys
import time

CID_BASE = 0x00990900
CTRL = {
    "avc": {"enable": CID_BASE + 379, "type": CID_BASE + 380, "layers": CID_BASE + 381},
    "hevc": {"type": CID_BASE + 606, "layers": CID_BASE + 607},
}
# Level controls: V4L2_CID_MPEG_VIDEO_H264_LEVEL and V4L2_CID_MPEG_VIDEO_HEVC_LEVEL.
LEVEL_CID = {"avc": CID_BASE + 359, "hevc": CID_BASE + 616}
VIDIOC_QUERYCTRL = 0xC0445624
VIDIOC_ENUM_FRAMESIZES = 0xC02C564A
V4L2_BUF_TYPE_VIDEO_CAPTURE_MPLANE = 9
FOURCC = {"avc": b"H264", "hevc": b"HEVC"}

# Levels in V4L2 menu order (enum v4l2_mpeg_video_h264_level / _hevc_level), with
# the limits of ITU-T H.264 Table A-1 (MaxMBPS, MaxFS in macroblocks, MaxBR in
# kbit/s for Baseline/Main; High allows 1.25x) and H.265 Table A.8 (MaxLumaPs,
# MaxLumaSr in samples, Main tier MaxBR in kbit/s). Level 1b (AVC index 1) is
# never selected.
AVC_LEVELS = [
    ("1.0", 0, 1485, 99, 64), ("1.1", 2, 3000, 396, 192), ("1.2", 3, 6000, 396, 384),
    ("1.3", 4, 11880, 396, 768), ("2.0", 5, 11880, 396, 2000), ("2.1", 6, 19800, 792, 4000),
    ("2.2", 7, 20250, 1620, 4000), ("3.0", 8, 40500, 1620, 10000),
    ("3.1", 9, 108000, 3600, 14000), ("3.2", 10, 216000, 5120, 20000),
    ("4.0", 11, 245760, 8192, 20000), ("4.1", 12, 245760, 8192, 50000),
    ("4.2", 13, 522240, 8704, 50000), ("5.0", 14, 589824, 22080, 135000),
    ("5.1", 15, 983040, 36864, 240000), ("5.2", 16, 2073600, 36864, 240000),
    ("6.0", 17, 4177920, 139264, 240000), ("6.1", 18, 8355840, 139264, 480000),
    ("6.2", 19, 16711680, 139264, 800000),
]
HEVC_LEVELS = [
    ("1.0", 0, 36864, 552960, 128), ("2.0", 1, 122880, 3686400, 1500),
    ("2.1", 2, 245760, 7372800, 3000), ("3.0", 3, 552960, 16588800, 6000),
    ("3.1", 4, 983040, 33177600, 10000), ("4.0", 5, 2228224, 66846720, 12000),
    ("4.1", 6, 2228224, 133693440, 20000), ("5.0", 7, 8912896, 267386880, 25000),
    ("5.1", 8, 8912896, 534773760, 40000), ("5.2", 9, 8912896, 1069547520, 60000),
    ("6.0", 10, 35651584, 1069547520, 60000), ("6.1", 11, 35651584, 2139095040, 120000),
    ("6.2", 12, 35651584, 4278190080, 240000),
]


def ctz(value):
    count = 0
    while value and not value & 1:
        value >>= 1
        count += 1
    return count


def expected_tid(index, layers):
    """Temporal id of the frame at <index> after a cycle start, dyadic HierP."""
    period = 1 << (layers - 1)
    rem = index % period
    if rem == 0:
        return 0
    return layers - 1 - ctz(rem)


def enh_layers(layers):
    """Layer-count control value for <layers> temporal layers (TId 0..layers-1).

    The drivers take the number of enhancement layers: qcom-iris adds the
    base layer itself (iris_set_layer_count_gen2, "layer_count += 1") and
    HFI gen1 sends the value as HFI_PROPERTY_PARAM_VENC_HIER_P_MAX_NUM_ENH_LAYER.
    """
    return layers - 1


def parse_plan(text):
    """'3:24,2:24' -> [(3, 24), (2, 24)]"""
    plan = []
    for part in text.split(","):
        layers, count = part.split(":")
        layers, count = int(layers), int(count)
        if layers < 1 or layers > 6 or count < 1:
            raise ValueError("bad plan entry " + part)
        plan.append((layers, count))
    return plan


def cmd_gen_yuv(args):
    width, height = args.width, args.height
    base_y = bytes((i * 3 + (i >> 5)) & 255 for i in range(width))
    base_y2 = base_y * 2
    base_c = bytes((128 + ((i * 5) % 64)) & 255 for i in range(width))
    base_c2 = base_c * 2
    with open(args.out, "wb") as out:
        for frame in range(args.frames):
            for row in range(height):
                off = (row * 5 + frame * 11) % width
                out.write(base_y2[off:off + width])
            for row in range(height // 2):
                off = (row * 3 + frame * 7) % width
                out.write(base_c2[off:off + width])
    size = os.path.getsize(args.out)
    print("yuv=%s frames=%d bytes=%d" % (args.out, args.frames, size))
    return 0


def query_ctrl(fd, cid):
    buf = bytearray(struct.pack("=II32siiiiI2I", cid, 0, b"", 0, 0, 0, 0, 0, 0, 0))
    try:
        fcntl.ioctl(fd, VIDIOC_QUERYCTRL, buf)
    except OSError:
        return None
    _id, _type, _name, vmin, vmax, step, default, flags, _r1, _r2 = struct.unpack(
        "=II32siiiiI2I", bytes(buf))
    if flags & 1:
        return None
    return vmin, vmax, step, default


def max_size(fd, codec):
    best = None
    for index in range(16):
        buf = bytearray(struct.pack("=III24sII", index, struct.unpack(
            "<I", FOURCC[codec])[0], 0, b"", 0, 0))
        try:
            fcntl.ioctl(fd, VIDIOC_ENUM_FRAMESIZES, buf)
        except OSError:
            break
        _i, _fmt, ftype = struct.unpack_from("=III", buf, 0)
        if ftype == 1:
            w, h = struct.unpack_from("=II", buf, 12)
        else:
            w = struct.unpack_from("=I", buf, 16)[0]
            h = struct.unpack_from("=I", buf, 28)[0]
        if best is None or w * h > best[0] * best[1]:
            best = (w, h)
    return best


def set_capture_codec(fd, codec):
    """VIDIOC_S_FMT of the encoder bitstream (capture) queue to <codec>.

    msm_vidc opens every encoder instance as H.264 and creates the controls of
    another codec only when S_FMT changes it (msm_venc.c msm_venc_codec_change),
    so the HEVC controls do not exist before this call. Returns 0 or the errno.
    """
    union_off = 8 if struct.calcsize("P") == 8 else 4
    size = union_off + 200
    request = 0xC0005605 | (size << 16)
    buf = bytearray(size)
    struct.pack_into("=I", buf, 0, V4L2_BUF_TYPE_VIDEO_CAPTURE_MPLANE)
    struct.pack_into("=III", buf, union_off, 1280, 720, struct.unpack("<I", FOURCC[codec])[0])
    buf[union_off + 180] = 1  # num_planes, after 8 plane_fmt entries of 20 bytes
    try:
        fcntl.ioctl(fd, request, buf)
    except OSError as err:
        return err.errno or 1
    return 0


def cmd_caps(args):
    try:
        fd = os.open(args.dev, os.O_RDWR | os.O_NONBLOCK)
    except OSError as err:
        print("caps: cannot open %s: %s" % (args.dev, err))
        return 2
    try:
        fmt_rc = set_capture_codec(fd, args.codec)
        ids = CTRL[args.codec]
        layers = query_ctrl(fd, ids["layers"])
        hier_type = query_ctrl(fd, ids["type"])
        enable = query_ctrl(fd, ids["enable"]) if "enable" in ids else None
        level = query_ctrl(fd, LEVEL_CID[args.codec])
        size = max_size(fd, args.codec)
    finally:
        os.close(fd)
    print("caps dev=%s codec=%s s_fmt_errno=%d layers=%s type=%s enable=%s level=%s max_size=%s" % (
        args.dev, args.codec, fmt_rc, layers, hier_type, enable, level, size))
    if layers is None or hier_type is None:
        return 3
    print("layers_min=%d layers_max=%d" % (layers[0], layers[1]))
    if level:
        print("level_min=%d level_max=%d" % (level[0], level[1]))
    if size:
        print("max_width=%d max_height=%d" % size)
    return 0


def required_level(codec, width, height, fps, bitrate):
    """(name, menu index) of the lowest level that carries the stream, or None."""
    kbps = (bitrate + 999) // 1000
    if codec == "avc":
        mbs = ((width + 15) // 16) * ((height + 15) // 16)
        for name, index, max_mbps, max_fs, max_br in AVC_LEVELS:
            # High profile: MaxBR x 1.25 (H.264 Table A-2, cpbBrVclFactor 1250).
            if mbs <= max_fs and mbs * fps <= max_mbps and kbps * 4 <= max_br * 5:
                return name, index
        return None
    samples = width * height
    for name, index, max_ps, max_sr, max_br in HEVC_LEVELS:
        if samples <= max_ps and samples * fps <= max_sr and kbps <= max_br:
            return name, index
    return None


def cmd_level(args):
    need = required_level(args.codec, args.width, args.height, args.fps, args.bitrate)
    if need is None:
        print("level: no %s level carries %dx%d@%d at %d bit/s" % (
            args.codec, args.width, args.height, args.fps, args.bitrate))
        return 3
    name, index = need
    if args.max is not None and index > args.max:
        print("level: %dx%d@%d at %d bit/s needs %s level %s (menu index %d), the driver maximum is "
              "index %d" % (args.width, args.height, args.fps, args.bitrate, args.codec, name, index,
                            args.max))
        return 3
    print(name)
    return 0


def cmd_mkcfg(args):
    avc = args.codec == "avc"
    name = "AVC" if avc else "HEVC"
    plan = parse_plan(args.plan)
    total = sum(count for _l, count in plan)
    static = [
        {"Id": "Profile", "Vtype": "String", "Value": "HIGH" if avc else "MAIN"},
        {"Id": "Level", "Vtype": "String", "Value": args.level},
        {"Id": "FrameRC", "Vtype": "Int", "Value": 1},
        {"Id": "BitRate", "Vtype": "Int", "Value": args.bitrate},
        {"Id": "BitRateMode", "Vtype": "String", "Value": "VBR"},
        {"Id": "PrefixHeaderMode", "Vtype": "String", "Value": "JOINED"},
        {"Id": "GOPSize", "Vtype": "Int", "Value": total + 1},
    ]
    if not avc:
        # The shipped HEVC encoder config of Video_V4L2_Runner sets HIGH.
        static.append({"Id": "Tier", "Vtype": "String", "Value": "HIGH"})
    if args.layers_enabled:
        if avc:
            static.append({"Id": "HierarchicalCoding", "Vtype": "Int", "Value": 1})
        static.append({"Id": "HierarchicalCodingType", "Vtype": "String", "Value": "HierP"})
        static.append({"Id": "HierarchicalLayerCount", "Vtype": "Int",
                       "Value": enh_layers(plan[0][0])})
    if args.refresh > 0:
        static.append({"Id": "IntraRefreshType", "Vtype": "String", "Value": "RANDOM"})
        static.append({"Id": "IntraRefreshPeriod", "Vtype": "Int", "Value": args.refresh})
    dynamic = []
    pos = 0
    for layers, count in plan[1:]:
        pos += plan[len(dynamic)][1]
        dynamic.append({"Fnum": pos, "Id": "HierarchicalLayerCount",
                        "Vtype": "Int", "Value": enh_layers(layers)})
    test = {
        "Domain": "Encoder", "InputPath": args.input, "NumFrames": total,
        "CodecName": name, "PixelFormat": "NV12", "Width": args.width,
        "Height": args.height, "Outputpath": args.output,
        "InputBufferCount": 8, "OutputBufferCount": 32,
        # Same buffer settings as the shipped Video_V4L2_Runner encoder
        # configs. With 8 bitstream buffers and the min-buffer query enabled,
        # the query failed and VIDIOC_QUERYBUF failed before the first frame.
        "UseMinBufferCtrl": False,
        "OperatingRate": args.fps, "FrameRate": args.fps,
        "StaticControls": static, "DynamicControls": dynamic,
        "MemoryType": "MMAP",
    }
    cfg = {"ExecutionMode": "Sequential",
           "TestCases": [{"Name": "Encoder Testcase", "TestConfigs": test}]}
    with open(args.out, "w") as fobj:
        json.dump(cfg, fobj, indent=2)
        fobj.write("\n")
    print("cfg=%s frames=%d dynamic=%s" % (args.out, total, dynamic))
    return 0


def cmd_mkdeccfg(args):
    test = {
        "Domain": "Decoder", "InputPath": args.input, "NumFrames": -1,
        "CodecName": "AVC" if args.codec == "avc" else "HEVC",
        "PixelFormat": "NV12", "Width": args.width, "Height": args.height,
        "Outputpath": args.output, "InputBufferCount": 8,
        "OutputBufferCount": 8, "MemoryType": "MMAP",
    }
    cfg = {"ExecutionMode": "Sequential",
           "TestCases": [{"Name": "Decoder Testcase", "TestConfigs": test}]}
    with open(args.out, "w") as fobj:
        json.dump(cfg, fobj, indent=2)
        fobj.write("\n")
    print("cfg=%s" % args.out)
    return 0


def split_nals(data):
    """Yield (start, end) of each NAL unit payload in an Annex-B stream."""
    pos = data.find(b"\x00\x00\x01")
    starts = []
    while pos >= 0:
        starts.append(pos + 3)
        pos = data.find(b"\x00\x00\x01", pos + 3)
    for i, start in enumerate(starts):
        end = starts[i + 1] - 3 if i + 1 < len(starts) else len(data)
        while end > start and data[end - 1] == 0:
            end -= 1
        yield start, end


def analyse(data, codec):
    """Group NAL units into frames: list of dicts."""
    frames = []
    pending = []  # non-VCL NAL ranges waiting for the next frame
    prefix_tid = None
    has_prefix = False
    for start, end in split_nals(data):
        if end <= start:
            continue
        first = data[start]
        if codec == "hevc":
            ntype = (first >> 1) & 0x3F
            if end - start < 3:
                continue
            tid = (data[start + 1] & 7) - 1
            if ntype < 32:
                new_pic = bool(data[start + 2] & 0x80)
                if new_pic or not frames:
                    frames.append({"nals": pending, "tid": tid,
                                   "idr": 16 <= ntype <= 21, "ref": True,
                                   "type": ntype})
                    pending = []
                frames[-1]["nals"].append((start, end))
                frames[-1]["tid"] = min(frames[-1]["tid"], tid)
            else:
                pending.append((start, end))
        else:
            ntype = first & 0x1F
            ref_idc = (first >> 5) & 3
            if ntype == 14 and end - start >= 4:
                has_prefix = True
                if data[start + 1] & 0x80:
                    prefix_tid = data[start + 3] >> 5
                else:
                    prefix_tid = 0
                pending.append((start, end))
            elif ntype in (1, 5):
                new_pic = bool(data[start + 1] & 0x80)
                if new_pic or not frames:
                    frames.append({"nals": pending, "tid": prefix_tid,
                                   "idr": ntype == 5, "ref": ref_idc != 0,
                                   "type": ntype})
                    pending = []
                    prefix_tid = None
                frames[-1]["nals"].append((start, end))
            else:
                pending.append((start, end))
    return frames, pending, has_prefix


def cmd_nals(args):
    try:
        plan = parse_plan(args.plan)
        with open(args.file, "rb") as fobj:
            data = fobj.read()
    except (OSError, ValueError) as err:
        print("nals: %s" % err)
        return 2
    frames, trailer, has_prefix = analyse(data, args.codec)
    total = sum(count for _l, count in plan)
    mode = "nal-header"
    if args.codec == "avc" and not has_prefix:
        mode = "ref-idc-pattern"
    print("stream=%s bytes=%d frames=%d expected_frames=%d tid_source=%s" % (
        args.file, len(data), len(frames), total, mode))
    if not frames:
        print("FAIL no coded pictures found")
        return 1
    # expected cycle per frame; an IDR restarts the cycle (and keeps its layer
    # count), the plan segment changes at the planned frame number
    want = []
    seg_layers = []
    for layers, count in plan:
        seg_layers.extend([layers] * count)
    cycle_start = 0
    for idx in range(len(frames)):
        layers = seg_layers[idx] if idx < len(seg_layers) else plan[-1][0]
        if idx > 0 and idx < len(seg_layers) and seg_layers[idx] != seg_layers[idx - 1]:
            cycle_start = idx
        if frames[idx]["idr"]:
            cycle_start = idx
        want.append(expected_tid(idx - cycle_start, layers))
    bad = []
    if mode == "ref-idc-pattern":
        # the top layer is the only one no other frame references
        for idx, frame in enumerate(frames):
            layers = seg_layers[idx] if idx < len(seg_layers) else plan[-1][0]
            top = layers > 1 and want[idx] == layers - 1
            if top == frame["ref"]:
                bad.append(idx)
        # no temporal id is present in the stream: report what was measured
        # (reference or non-reference), never a synthetic tid
        for idx in range(len(frames)):
            frames[idx]["tid"] = "ref" if frames[idx]["ref"] else "nonref"
    else:
        for idx, frame in enumerate(frames):
            if frame["tid"] != want[idx]:
                bad.append(idx)
    lines = []
    for idx, frame in enumerate(frames):
        lines.append("%d:t%s%s" % (idx, frame["tid"], "I" if frame["idr"] else ""))
    limit = args.show
    print("frame:tid sequence (%d shown of %d): %s%s" % (
        min(limit, len(lines)), len(lines), " ".join(lines[:limit]),
        " ..." if len(lines) > limit else ""))
    print("expected tid sequence: %s%s" % (
        " ".join(str(v) for v in want[:limit]), " ..." if len(want) > limit else ""))
    tids = {}
    for frame in frames:
        tids[frame["tid"]] = tids.get(frame["tid"], 0) + 1
    print("tid_histogram=%s" % json.dumps(tids, sort_keys=True))
    verdict = 0
    unverified = []
    if mode == "ref-idc-pattern" and not bad:
        # only 'top layer is non-reference' is proven; the odd frames are
        # non-reference for 2, 3 and 4 layers alike
        unverified = sorted({l for l, _c in plan if l > 2})
    if len(frames) != total:
        print("FAIL frame count %d, planned %d" % (len(frames), total))
        verdict = 1
    if bad:
        first = bad[0]
        print("FAIL temporal-id mismatch at %d frame(s), first at frame %d: "
              "got %s want %s" % (len(bad), first, frames[first]["tid"], want[first]))
        verdict = 1
    base = [f for f, w in zip(frames, want) if w == 0]
    print("base_frames=%d" % len(base))
    if args.base_out and not bad:
        with open(args.base_out, "wb") as out:
            drop = set()
            for frame, wtid in zip(frames, want):
                if wtid != 0:
                    drop.update(frame["nals"])
            for start, end in split_nals(data):
                if (start, end) in drop:
                    continue
                out.write(b"\x00\x00\x00\x01")
                out.write(data[start:end])
        print("base_layer_file=%s bytes=%d" % (args.base_out, os.path.getsize(args.base_out)))
    if args.expect_base is not None and len(base) != args.expect_base:
        print("FAIL base layer holds %d frames, expected %d" % (len(base), args.expect_base))
        verdict = 1
    if verdict == 0 and unverified:
        print("UNVERIFIED stream has no prefix NAL temporal ids: only the "
              "top-layer non-reference pattern was checked, which a 2-layer "
              "stream also produces, so layer counts %s cannot be told apart" %
              ",".join(str(v) for v in unverified))
        return 3
    return verdict


def cmd_timed(args):
    cmd = args.cmd[1:] if args.cmd and args.cmd[0] == "--" else args.cmd
    begin = time.monotonic()
    rc = 0
    with open(args.log, "ab") as log:
        try:
            proc = subprocess.run(cmd, stdout=log, stderr=subprocess.STDOUT,
                                  timeout=args.timeout, check=False)
            rc = proc.returncode
        except subprocess.TimeoutExpired:
            rc = 124
        except OSError as err:
            log.write(("exec failed: %s\n" % err).encode())
            rc = 127
    print("elapsed=%.3f rc=%d" % (time.monotonic() - begin, rc))
    return 0


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="cmd_name", required=True)
    p = sub.add_parser("gen-yuv")
    p.add_argument("--width", type=int, required=True)
    p.add_argument("--height", type=int, required=True)
    p.add_argument("--frames", type=int, required=True)
    p.add_argument("--out", required=True)
    p.set_defaults(func=cmd_gen_yuv)
    p = sub.add_parser("caps")
    p.add_argument("--dev", required=True)
    p.add_argument("--codec", choices=("avc", "hevc"), required=True)
    p.set_defaults(func=cmd_caps)
    p = sub.add_parser("level")
    p.add_argument("--codec", choices=("avc", "hevc"), required=True)
    p.add_argument("--width", type=int, required=True)
    p.add_argument("--height", type=int, required=True)
    p.add_argument("--fps", type=int, default=30)
    p.add_argument("--bitrate", type=int, default=8000000)
    p.add_argument("--max", type=int, help="driver maximum level menu index (QUERYCTRL)")
    p.set_defaults(func=cmd_level)
    p = sub.add_parser("mkcfg")
    p.add_argument("--codec", choices=("avc", "hevc"), required=True)
    p.add_argument("--width", type=int, required=True)
    p.add_argument("--height", type=int, required=True)
    p.add_argument("--plan", required=True, help="layers:frames[,layers:frames]")
    p.add_argument("--input", required=True)
    p.add_argument("--output", required=True)
    p.add_argument("--level", default="5.0")
    p.add_argument("--bitrate", type=int, default=8000000)
    p.add_argument("--fps", type=int, default=30)
    p.add_argument("--refresh", type=int, default=0)
    p.add_argument("--no-layers", dest="layers_enabled", action="store_false")
    p.add_argument("--out", required=True)
    p.set_defaults(func=cmd_mkcfg, layers_enabled=True)
    p = sub.add_parser("mkdeccfg")
    p.add_argument("--codec", choices=("avc", "hevc"), required=True)
    p.add_argument("--width", type=int, required=True)
    p.add_argument("--height", type=int, required=True)
    p.add_argument("--input", required=True)
    p.add_argument("--output", required=True)
    p.add_argument("--out", required=True)
    p.set_defaults(func=cmd_mkdeccfg)
    p = sub.add_parser("nals")
    p.add_argument("--codec", choices=("avc", "hevc"), required=True)
    p.add_argument("--file", required=True)
    p.add_argument("--plan", required=True)
    p.add_argument("--base-out")
    p.add_argument("--expect-base", type=int)
    p.add_argument("--show", type=int, default=64)
    p.set_defaults(func=cmd_nals)
    p = sub.add_parser("timed")
    p.add_argument("--timeout", type=float, required=True)
    p.add_argument("--log", required=True)
    p.add_argument("cmd", nargs=argparse.REMAINDER)
    p.set_defaults(func=cmd_timed)
    args = parser.parse_args()
    return args.func(args)


if __name__ == "__main__":
    sys.exit(main())
