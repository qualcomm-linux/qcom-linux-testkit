#!/usr/bin/env python3
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
"""Write a synthetic HEVC Main10 Annex B stream: VPS, SPS, PPS and one IDR slice.

usage: gen_hevc_main10.py OUTPUT [hdr10|sdr] [WIDTH HEIGHT]

The parameter sets are valid (Main10 profile, 10-bit luma and chroma, and for
hdr10 the BT.2020 / SMPTE ST 2084 / BT.2020 non-constant luminance VUI colour
description). The slice header is valid but the slice data is filler, so the
stream is meant for format negotiation (V4L2 SOURCE_CHANGE, CAPTURE format
enumeration, colorimetry), never for frame decode checks.
"""
import sys


class Bits:
    def __init__(self):
        self.v = []

    def u(self, n, val):
        for i in range(n - 1, -1, -1):
            self.v.append((val >> i) & 1)

    def z(self, count):
        self.u(count, 0)

    def ue(self, val):
        val += 1
        n = val.bit_length()
        self.u(n - 1, 0)
        self.u(n, val)

    def se(self, val):
        self.ue(2 * val - 1 if val > 0 else -2 * val)

    def trailing(self):
        self.v.append(1)
        while len(self.v) % 8:
            self.v.append(0)

    def data(self):
        out = bytearray()
        for i in range(0, len(self.v), 8):
            b = 0
            for bit in self.v[i:i + 8]:
                b = (b << 1) | bit
            out.append(b)
        return bytes(out)


def ptl(b):
    b.u(2, 0)
    b.u(1, 0)
    b.u(5, 2)                       # general_profile_idc: Main10
    b.u(32, (1 << 30) | (1 << 29))  # compatibility flags 1 and 2
    b.u(1, 1)                       # progressive_source_flag
    b.u(1, 0)
    b.u(1, 0)
    b.u(1, 1)                       # frame_only_constraint_flag
    b.z(44)                         # reserved bits
    b.u(8, 120)                     # general_level_idc 4.0


def nal(kind, payload):
    out = bytearray()
    zeros = 0
    for byte in payload:
        if zeros >= 2 and byte <= 3:
            out.append(3)
            zeros = 0
        out.append(byte)
        zeros = zeros + 1 if byte == 0 else 0
    return b"\x00\x00\x00\x01" + bytes([kind << 1, 1]) + bytes(out)


def vps():
    b = Bits()
    b.u(4, 0)
    b.u(1, 1)
    b.u(1, 1)
    b.u(6, 0)
    b.u(3, 0)
    b.u(1, 1)
    b.u(16, 0xFFFF)
    ptl(b)
    b.u(1, 1)
    b.ue(1)
    b.ue(0)
    b.ue(0)
    b.u(6, 0)
    b.ue(0)
    b.u(1, 0)
    b.u(1, 0)
    b.trailing()
    return nal(32, b.data())


def sps(width, height, hdr):
    b = Bits()
    b.u(4, 0)
    b.u(3, 0)
    b.u(1, 1)
    ptl(b)
    b.ue(0)
    b.ue(1)                         # 4:2:0
    b.ue(width)
    b.ue(height)
    b.u(1, 0)
    b.ue(2)                         # bit_depth_luma_minus8: 10 bit
    b.ue(2)                         # bit_depth_chroma_minus8
    b.ue(4)
    b.u(1, 1)
    b.ue(1)
    b.ue(0)
    b.ue(0)
    b.ue(0)                         # min CB 8
    b.ue(3)                         # CTB 64
    b.ue(0)
    b.ue(3)
    b.ue(0)
    b.ue(0)
    b.z(4)                          # scaling list, amp, sao, pcm
    b.ue(0)                         # short term ref pic sets
    b.z(3)                          # long term, temporal mvp, strong intra
    if hdr:
        b.u(1, 1)                   # vui_parameters_present_flag
        b.z(2)                      # aspect ratio, overscan
        b.u(1, 1)                   # video_signal_type_present_flag
        b.u(3, 5)
        b.u(1, 0)                   # limited range
        b.u(1, 1)                   # colour_description_present_flag
        b.u(8, 9)                   # BT.2020 primaries
        b.u(8, 16)                  # SMPTE ST 2084 transfer
        b.u(8, 9)                   # BT.2020 non-constant luminance
        b.z(7)                      # chroma loc .. bitstream restriction
    else:
        b.u(1, 0)
    b.u(1, 0)                       # sps_extension_present_flag
    b.trailing()
    return nal(33, b.data())


def pps():
    b = Bits()
    b.ue(0)
    b.ue(0)
    b.z(1 + 1 + 3 + 1 + 1)          # dependent, output flag, extra bits, sdh, cabac init
    b.ue(0)
    b.ue(0)
    b.se(0)
    b.z(3)                          # constrained intra, transform skip, cu qp delta
    b.se(0)
    b.se(0)
    b.z(8)                          # slice chroma qp, weighted x2, bypass, tiles, sync, lf, deblock
    b.z(2)                          # scaling list data, lists modification
    b.ue(0)
    b.z(2)                          # slice header extension, pps extension
    b.trailing()
    return nal(34, b.data())


def slice_idr():
    b = Bits()
    b.u(1, 1)                       # first_slice_segment_in_pic_flag
    b.u(1, 0)                       # no_output_of_prior_pics_flag
    b.ue(0)
    b.ue(2)                         # I slice
    b.se(0)
    b.trailing()
    return nal(19, b.data() + bytes((0x5A, 0xA5) * 256))


def main():
    if len(sys.argv) < 2:
        sys.stderr.write(__doc__)
        return 2
    hdr = len(sys.argv) > 2 and sys.argv[2] == "hdr10"
    width = int(sys.argv[3]) if len(sys.argv) > 3 else 1280
    height = int(sys.argv[4]) if len(sys.argv) > 4 else 720
    if width % 8 or height % 8 or width < 64 or height < 64:
        sys.stderr.write("width and height must be multiples of 8, at least 64\n")
        return 2
    with open(sys.argv[1], "wb") as f:
        f.write(vps() + sps(width, height, hdr) + pps() + slice_idr())
    return 0


if __name__ == "__main__":
    sys.exit(main())
