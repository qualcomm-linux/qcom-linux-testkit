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

Every frame is printed with its result, then one line:

  summary frames_ref=N frames_test=M compared=K <mode fields>

psnr fields: y_psnr_avg, y_psnr_min, worst_frame ("inf" for identical luma).
md5 fields: identical, first_difference (-1 when every compared frame is
identical).

Exit status: 0 when the comparison ran, 2 when a file is empty or does not
hold a whole number of frames, 1 for usage and read errors.
"""

import argparse
import hashlib
import math
import operator
import os
import sys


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


def cmd_md5(args, frame_bytes, _luma_bytes, count_ref, count_test):
    identical = 0
    first = -1
    compared = 0
    for index, (ref, test) in enumerate(zip(frames(args.ref, frame_bytes), frames(args.test, frame_bytes))):
        ref_md5 = hashlib.md5(ref).hexdigest()
        test_md5 = hashlib.md5(test).hexdigest()
        compared += 1
        if ref_md5 == test_md5:
            identical += 1
        elif first < 0:
            first = index
        print("frame %d ref=%s test=%s %s" % (index, ref_md5, test_md5, "same" if ref_md5 == test_md5 else "differs"))
    print("summary frames_ref=%d frames_test=%d compared=%d identical=%d first_difference=%d" % (
        count_ref, count_test, compared, identical, first))


def positive_even(text):
    value = int(text)
    if value < 2 or value % 2:
        raise argparse.ArgumentTypeError("must be an even number of at least 2")
    return value


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("mode", choices=("psnr", "md5"))
    parser.add_argument("--width", type=positive_even, required=True)
    parser.add_argument("--height", type=positive_even, required=True)
    parser.add_argument("--format", choices=("i420", "nv12"), default="i420",
                        help="both layouts have the same plane sizes, recorded for the log")
    parser.add_argument("ref")
    parser.add_argument("test")
    args = parser.parse_args()
    luma_bytes = args.width * args.height
    frame_bytes = luma_bytes * 3 // 2
    try:
        count_ref = frame_count(args.ref, frame_bytes)
        count_test = frame_count(args.test, frame_bytes)
    except CompareError as exc:
        print("yuv_frame_compare: %s" % exc, file=sys.stderr)
        return 2
    except OSError as exc:
        print("yuv_frame_compare: %s" % exc, file=sys.stderr)
        return 1
    print("input format=%s width=%d height=%d frame_bytes=%d ref=%s test=%s" % (
        args.format, args.width, args.height, frame_bytes, args.ref, args.test))
    try:
        (cmd_psnr if args.mode == "psnr" else cmd_md5)(args, frame_bytes, luma_bytes, count_ref, count_test)
    except OSError as exc:
        print("yuv_frame_compare: %s" % exc, file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
