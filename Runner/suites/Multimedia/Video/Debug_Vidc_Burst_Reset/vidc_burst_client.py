#!/usr/bin/env python3
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
"""Temporary debug experiment client: a burst of V4L2 encoder session setups.

  vidc_burst_client.py TOOLS_DIR NODE avc|hevc W H N START_AT

Waits until CLOCK_BOOTTIME reaches START_AT (seconds, the same clock as
/proc/uptime), then opens N encoder sessions one after the other, each set up
exactly like the video_rf_client.py "sessions" probe (S_FMT on both queues,
S_SELECTION crop, REQBUFS 32 on both queues, STREAMON on both queues). One
short line is printed and flushed before every ioctl ("BURST s=<n> <stage>
t=<ms>"), so a console cut by a SoC reset shows the last stage that was
entered. Closes every fd at the end and prints the SESSCAP line in the probe's
format.
"""
import errno
import fcntl
import os
import sys
import time


def now():
    return time.clock_gettime(time.CLOCK_BOOTTIME)


def main(argv):
    if len(argv) != 8:
        print(__doc__, file=sys.stderr)
        return 2
    sys.path.insert(0, argv[1])
    import video_rf_client as vrc  # noqa: E402 (the suite's own helper, from TOOLS)

    node, codec, w, h, most, start_at = argv[2], argv[3], int(argv[4]), int(argv[5]), int(argv[6]), float(argv[7])
    late = now() - start_at
    while now() < start_at:
        time.sleep(0.005)
    t0 = now()
    print("BURST begin node=%s codec=%s size=%dx%d n=%d start_late_ms=%d" % (
        node, codec, w, h, most, max(0, int(late * 1000))), flush=True)
    held, refusal = [], None
    for index in range(1, most + 1):
        def mark(stage):
            print("BURST s=%d %s t=%d" % (index, stage, int((now() - t0) * 1000)), flush=True)
        mark("open")
        try:
            fd = os.open(node, os.O_RDWR | os.O_NONBLOCK)
        except OSError as exc:
            refusal = ("open", exc.errno)
            break
        steps = [("S_FMT-CAP", vrc.VIDIOC_S_FMT, vrc.fmt_mp(vrc.CAP_MP, vrc.CODED[codec], w, h, w * h * 3 // 2)),
                 ("S_FMT-OUT", vrc.VIDIOC_S_FMT, vrc.fmt_mp(vrc.OUT_MP, b"NV12", w, h)),
                 ("S_SELECTION", vrc.VIDIOC_S_SELECTION, vrc.sel_crop(w, h)),
                 ("REQBUFS-OUT", vrc.VIDIOC_REQBUFS,
                  bytearray(vrc.struct.pack("=IIII4x", vrc.ENC_BUFFERS, vrc.OUT_MP, vrc.MEM_MMAP, 0))),
                 ("REQBUFS-CAP", vrc.VIDIOC_REQBUFS,
                  bytearray(vrc.struct.pack("=IIII4x", vrc.ENC_BUFFERS, vrc.CAP_MP, vrc.MEM_MMAP, 0))),
                 ("STREAMON-OUT", vrc.VIDIOC_STREAMON, bytearray(vrc.struct.pack("=I", vrc.OUT_MP))),
                 ("STREAMON-CAP", vrc.VIDIOC_STREAMON, bytearray(vrc.struct.pack("=I", vrc.CAP_MP)))]
        failed = None
        for stage, req, buf in steps:
            mark(stage)
            try:
                fcntl.ioctl(fd, req, buf)
            except OSError as exc:
                failed = (stage, exc.errno)
                break
        if failed:
            os.close(fd)
            refusal = failed
            break
        held.append(fd)
        print("SESSCAP-HELD n=%d node=%s size=%dx%d codec=%s t=%d" % (
            len(held), node, w, h, codec, int((now() - t0) * 1000)), flush=True)
    for fd in held:
        os.close(fd)
    print("BURST closed n=%d t=%d" % (len(held), int((now() - t0) * 1000)), flush=True)
    if refusal is None:
        print("SESSCAP status=all accepted=%d max=%d node=%s size=%dx%d codec=%s" % (len(held), most, node, w, h, codec))
        return 0
    name = errno.errorcode.get(refusal[1], str(refusal[1]))
    load = refusal[0].split("-")[0] in vrc.LOAD_STAGES and refusal[1] in vrc.LOAD_REFUSAL
    print("SESSCAP status=%s accepted=%d max=%d node=%s size=%dx%d codec=%s stage=%s errno=%s" % (
        "refused" if load else "error", len(held), most, node, w, h, codec, refusal[0], name))
    return 0 if load else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv))
