#!/usr/bin/env python3
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
"""Repack a raw NV12 file into planar I420 frames, for images without FFmpeg.

V4L2 decoders write NV12 (luma, then interleaved UV), while many decode
references hash planar frames (the md5 column of an FFmpeg
"-pix_fmt yuv420p -f framemd5" run, JCT-VC and libvpx md5 files). This
client splits the interleaved UV plane of every frame into U then V, which is
lossless, and needs no third-party module:

  nv12_planar_repack.py --width W --height H INPUT OUTPUT

Frames are tightly packed: width * height luma bytes, then
2 * ceil(width / 2) * ceil(height / 2) chroma bytes. One line is printed:

  frames=N frame_bytes=B input=INPUT output=OUTPUT

Exit status: 0 when OUTPUT was written, 2 when INPUT is empty or does not
hold a whole number of frames, 1 for usage, read and write errors.
"""

import argparse
import os
import sys


def frame_layout(width, height):
    """(frame bytes, luma bytes) of one tightly packed 4:2:0 frame."""
    chroma = ((width + 1) // 2) * ((height + 1) // 2)
    luma = width * height
    return luma + 2 * chroma, luma


def repack(frame, luma):
    """The NV12 frame in I420 layout."""
    uv = frame[luma:]
    return frame[:luma] + uv[0::2] + uv[1::2]


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--width", type=int, required=True)
    parser.add_argument("--height", type=int, required=True)
    parser.add_argument("input")
    parser.add_argument("output")
    args = parser.parse_args(argv)
    if args.width <= 0 or args.height <= 0:
        parser.error("--width and --height must be positive")
    frame_bytes, luma = frame_layout(args.width, args.height)
    try:
        size = os.path.getsize(args.input)
    except OSError as err:
        print("cannot read %s: %s" % (args.input, err), file=sys.stderr)
        return 1
    if size == 0 or size % frame_bytes:
        print("%s holds %d bytes, not a whole number of %dx%d NV12 frames of %d bytes" % (
            args.input, size, args.width, args.height, frame_bytes), file=sys.stderr)
        return 2
    frames = size // frame_bytes
    try:
        with open(args.input, "rb") as src, open(args.output, "wb") as dst:
            for _ in range(frames):
                frame = src.read(frame_bytes)
                if len(frame) != frame_bytes:
                    print("short read in %s" % args.input, file=sys.stderr)
                    return 1
                dst.write(repack(frame, luma))
    except OSError as err:
        print("cannot repack %s into %s: %s" % (args.input, args.output, err), file=sys.stderr)
        return 1
    print("frames=%d frame_bytes=%d input=%s output=%s" % (frames, frame_bytes, args.input, args.output))
    return 0


if __name__ == "__main__":
    sys.exit(main())
