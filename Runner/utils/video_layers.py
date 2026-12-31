#!/usr/bin/env python3
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

"""Helpers for the V4L2 encoder temporal-layer (hierarchical-P) suites.

Sub-commands: gen-yuv, caps, mkcfg, nals, timed.  See each --help.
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
VIDIOC_QUERYCTRL = 0xC0445624
VIDIOC_ENUM_FRAMESIZES = 0xC02C564A
FOURCC = {"avc": b"H264", "hevc": b"HEVC"}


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


def cmd_caps(args):
    try:
        fd = os.open(args.dev, os.O_RDWR | os.O_NONBLOCK)
    except OSError as err:
        print("caps: cannot open %s: %s" % (args.dev, err))
        return 2
    try:
        ids = CTRL[args.codec]
        layers = query_ctrl(fd, ids["layers"])
        hier_type = query_ctrl(fd, ids["type"])
        enable = query_ctrl(fd, ids["enable"]) if "enable" in ids else None
        size = max_size(fd, args.codec)
    finally:
        os.close(fd)
    print("caps dev=%s codec=%s layers=%s type=%s enable=%s max_size=%s" % (
        args.dev, args.codec, layers, hier_type, enable, size))
    if layers is None or hier_type is None:
        return 3
    print("layers_min=%d layers_max=%d" % (layers[0], layers[1]))
    if size:
        print("max_width=%d max_height=%d" % size)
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
