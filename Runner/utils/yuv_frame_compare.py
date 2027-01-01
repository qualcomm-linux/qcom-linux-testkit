#!/usr/bin/env python3
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
"""Compare two raw 8-bit 4:2:0 video files frame by frame.

Images without FFmpeg still need a quality metric for hardware codec output,
so this client reads tightly packed I420 or NV12 frames (width * height luma
bytes, then width * height / 2 chroma bytes) with no third-party module:

  psnr REF TEST   per-frame luma PSNR of TEST against REF, and the PSNR of
                  the mean luma squared error over the compared frames (the
                  "average" FFmpeg's psnr filter reports)
  md5 REF TEST    per-frame md5 of both files and whether every frame of TEST
                  equals the frame of REF at the same position

In md5 mode each side has its own layout (--ref-format, --test-format,
default --format). An NV12 frame is repacked to I420 (the interleaved UV
plane split into U then V) before it is hashed, which is lossless, so an
NV12 decode and an I420 decode of the same pictures hash the same. "list" is
a file of one 32-digit md5 per line, such as the md5 column of an FFmpeg
"-pix_fmt yuv420p -f framemd5" run, which hashes the same I420 bytes.

Every frame is printed with its result, then one line:

  summary frames_ref=N frames_test=M compared=K <mode fields>

psnr fields: y_psnr_avg, y_psnr_min, worst_frame ("inf" for identical luma).
md5 fields: identical, first_difference, first_ref, first_test.
first_difference is the index of the first frame whose md5 differs, or of
the first frame only one side has when the counts differ, -1 when both have
the same frames; first_ref and first_test are the md5s at that index
("none" for a side without that frame, "-" when there is no difference).

Exit status: 0 when the comparison ran, 2 when a file is empty or does not
hold a whole number of frames or md5s, 1 for usage and read errors.
"""

import argparse
import hashlib
import math
import operator
import os
import re
import sys

MD5 = re.compile(r"^[0-9a-f]{32}$")


class CompareError(Exception):
    """A file cannot be compared, the message names it."""


def frame_count(path, frame_bytes):
    size = os.path.getsize(path)
    if size == 0 or size % frame_bytes:
        raise CompareError("%s holds %d bytes, not a whole number of %d-byte frames" % (
            path, size, frame_bytes))
    return size // frame_bytes


def frames(path, frame_bytes):
    with open(path, "rb") as handle:
        while True:
            data = handle.read(frame_bytes)
            if not data:
                return
            yield data


def read_md5_list(path):
    """The md5s of a list file, one per line; a malformed line is an error."""
    hashes = []
    with open(path, "r", encoding="ascii", errors="replace") as handle:
        for number, line in enumerate(handle, 1):
            value = line.strip().lower()
            if not MD5.match(value):
                raise CompareError("%s line %d is not a 32-digit md5: %r" % (path, number, line.strip()[:40]))
            hashes.append(value)
    if not hashes:
        raise CompareError("%s holds no md5" % path)
    return hashes


def nv12_to_i420(frame, luma_bytes):
    """Split the interleaved UV plane of one NV12 frame into U then V."""
    chroma = frame[luma_bytes:]
    return frame[:luma_bytes] + chroma[0::2] + chroma[1::2]


def frame_md5s(path, layout, frame_bytes, luma_bytes):
    """Per-frame md5 of the I420 bytes of a raw file, or the md5s of a list."""
    if layout == "list":
        return read_md5_list(path)
    frame_count(path, frame_bytes)
    if layout == "nv12":
        return [hashlib.md5(nv12_to_i420(data, luma_bytes)).hexdigest() for data in frames(path, frame_bytes)]
    return [hashlib.md5(data).hexdigest() for data in frames(path, frame_bytes)]


def luma_sse(ref, test, luma_bytes):
    diff = list(map(operator.sub, ref[:luma_bytes], test[:luma_bytes]))
    return sum(map(operator.mul, diff, diff))


def psnr(mse):
    if mse == 0:
        return "inf"
    return "%.2f" % (10.0 * math.log10(255.0 * 255.0 / mse))


def cmd_psnr(args, frame_bytes, luma_bytes, count_ref, count_test):
    total = 0
    worst = None
    compared = 0
    for index, (ref, test) in enumerate(zip(frames(args.ref, frame_bytes), frames(args.test, frame_bytes))):
        sse = luma_sse(ref, test, luma_bytes)
        total += sse
        compared += 1
        print("frame %d y_psnr=%s" % (index, psnr(sse / luma_bytes)))
        if worst is None or sse > worst[1]:
            worst = (index, sse)
    print("summary frames_ref=%d frames_test=%d compared=%d y_psnr_avg=%s y_psnr_min=%s worst_frame=%d" % (
        count_ref, count_test, compared, psnr(total / (luma_bytes * compared)),
        psnr(worst[1] / luma_bytes), worst[0]))


def cmd_md5(args, frame_bytes, luma_bytes, _count_ref, _count_test):
    ref = frame_md5s(args.ref, args.ref_format, frame_bytes, luma_bytes)
    test = frame_md5s(args.test, args.test_format, frame_bytes, luma_bytes)
    identical = 0
    first = -1
    for index, (ref_md5, test_md5) in enumerate(zip(ref, test)):
        if ref_md5 == test_md5:
            identical += 1
        elif first < 0:
            first = index
        print("frame %d ref=%s test=%s %s" % (index, ref_md5, test_md5, "same" if ref_md5 == test_md5 else "differs"))
    compared = min(len(ref), len(test))
    if first < 0 and len(ref) != len(test):
        first = compared
    if first < 0:
        first_ref = first_test = "-"
    else:
        first_ref = ref[first] if first < len(ref) else "none"
        first_test = test[first] if first < len(test) else "none"
    print("summary frames_ref=%d frames_test=%d compared=%d identical=%d first_difference=%d first_ref=%s first_test=%s" % (
        len(ref), len(test), compared, identical, first, first_ref, first_test))


def positive_even(text):
    value = int(text)
    if value < 2 or value % 2:
        raise argparse.ArgumentTypeError("must be an even number of at least 2")
    return value


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("mode", choices=("psnr", "md5"))
    parser.add_argument("--width", type=positive_even)
    parser.add_argument("--height", type=positive_even)
    parser.add_argument("--format", choices=("i420", "nv12"), default="i420",
                        help="layout of both files unless --ref-format or --test-format is given")
    parser.add_argument("--ref-format", choices=("i420", "nv12", "list"),
                        help="md5 mode: layout of REF, default --format")
    parser.add_argument("--test-format", choices=("i420", "nv12", "list"),
                        help="md5 mode: layout of TEST, default --format")
    parser.add_argument("ref")
    parser.add_argument("test")
    args = parser.parse_args()
    args.ref_format = args.ref_format or args.format
    args.test_format = args.test_format or args.format
    if args.mode == "psnr" and "list" in (args.ref_format, args.test_format):
        parser.error("psnr compares pixels, a md5 list cannot be used")
    lists_only = args.mode == "md5" and args.ref_format == args.test_format == "list"
    if not lists_only and (args.width is None or args.height is None):
        parser.error("--width and --height are required for raw frames")
    luma_bytes = (args.width or 2) * (args.height or 2)
    frame_bytes = luma_bytes * 3 // 2
    count_ref = count_test = 0
    try:
        if args.mode == "psnr":
            count_ref = frame_count(args.ref, frame_bytes)
            count_test = frame_count(args.test, frame_bytes)
        print("input ref_format=%s test_format=%s width=%s height=%s frame_bytes=%s ref=%s test=%s" % (
            args.ref_format, args.test_format, args.width or "-", args.height or "-",
            "-" if lists_only else frame_bytes, args.ref, args.test))
        (cmd_psnr if args.mode == "psnr" else cmd_md5)(args, frame_bytes, luma_bytes, count_ref, count_test)
    except CompareError as exc:
        print("yuv_frame_compare: %s" % exc, file=sys.stderr)
        return 2
    except OSError as exc:
        print("yuv_frame_compare: %s" % exc, file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
