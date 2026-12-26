#!/usr/bin/env python3
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
"""Flush-seek client for the decode robustness suite (python3-gi, GStreamer 1.0).

Usage: video_seek_client.py [--count N] [--seed S] [--timeout SEC] -- PIPELINE...

Builds the pipeline with Gst.parse_launch, prerolls it, then performs N
flush+accurate seeks to seeded random positions in the first 90 percent of the
stream. Each seek must finish (ASYNC_DONE) within the timeout without a bus
error and buffers must flow on the element named "seeksink" afterwards. The
pipeline then plays to EOS.

Exit status: 0 pass, 1 failure, 2 timeout, 77 stream has no duration, 78 gi missing.
"""
import argparse
import random
import sys
import time

try:
    import gi
    gi.require_version("Gst", "1.0")
    from gi.repository import Gst
except (ImportError, ValueError) as exc:
    print("SEEK gi-missing: %s" % exc)
    sys.exit(78)


def wait_msg(bus, types, timeout):
    """Return the first message of the given types, or None on timeout."""
    return bus.timed_pop_filtered(int(timeout * Gst.SECOND),
                                  types | Gst.MessageType.ERROR)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--count", type=int, default=10)
    ap.add_argument("--seed", type=int, default=1)
    ap.add_argument("--timeout", type=float, default=30)
    ap.add_argument("pipeline", nargs="+")
    args = ap.parse_args()

    Gst.init(None)
    try:
        pipe = Gst.parse_launch(" ".join(args.pipeline))
    except Exception as exc:  # GLib.Error on a bad description
        print("SEEK FAIL parse_launch: %s" % exc)
        return 1
    bus = pipe.get_bus()
    sink = pipe.get_by_name("seeksink")
    counter = {"n": 0}
    if sink is not None:
        def probe(_pad, _info):
            counter["n"] += 1
            return Gst.PadProbeReturn.OK
        sink.get_static_pad("sink").add_probe(Gst.PadProbeType.BUFFER, probe)

    def fail(text, code=1):
        print("SEEK FAIL %s" % text)
        pipe.set_state(Gst.State.NULL)
        return code

    pipe.set_state(Gst.State.PAUSED)
    msg = wait_msg(bus, Gst.MessageType.ASYNC_DONE, args.timeout)
    if msg is None:
        return fail("preroll timeout after %.0fs" % args.timeout, 2)
    if msg.type == Gst.MessageType.ERROR:
        return fail("preroll error: %s" % msg.parse_error()[0].message)
    ok, duration = pipe.query_duration(Gst.Format.TIME)
    if not ok or duration <= 0:
        pipe.set_state(Gst.State.NULL)
        print("SEEK no-duration")
        return 77
    print("SEEK duration_ms=%d count=%d seed=%d" % (duration // 1000000, args.count, args.seed))
    rnd = random.Random(args.seed)
    pipe.set_state(Gst.State.PLAYING)
    flags = Gst.SeekFlags.FLUSH | Gst.SeekFlags.ACCURATE
    for i in range(1, args.count + 1):
        pos = int(rnd.random() * 0.9 * duration)
        before = counter["n"]
        t0 = time.monotonic()
        if not pipe.seek_simple(Gst.Format.TIME, flags, pos):
            return fail("seek %d to %dms refused" % (i, pos // 1000000))
        msg = wait_msg(bus, Gst.MessageType.ASYNC_DONE, args.timeout)
        if msg is None:
            return fail("seek %d to %dms: no ASYNC_DONE in %.0fs" % (i, pos // 1000000, args.timeout), 2)
        if msg.type == Gst.MessageType.ERROR:
            return fail("seek %d to %dms: bus error %s" % (i, pos // 1000000, msg.parse_error()[0].message))
        # drop an EOS left over from before this seek, it must not satisfy the final check
        while bus.pop_filtered(Gst.MessageType.EOS) is not None:
            pass
        # buffers must flow again after the flush
        flow_deadline = time.monotonic() + args.timeout
        while sink is not None and counter["n"] <= before and time.monotonic() < flow_deadline:
            err = bus.pop_filtered(Gst.MessageType.ERROR | Gst.MessageType.EOS)
            if err is not None:
                if err.type == Gst.MessageType.ERROR:
                    return fail("seek %d: bus error %s" % (i, err.parse_error()[0].message))
                break
            time.sleep(0.02)
        if sink is not None and counter["n"] <= before:
            return fail("seek %d to %dms: no buffer after the flush" % (i, pos // 1000000), 2)
        print("SEEK %d pos_ms=%d done_ms=%d buffers=%d" % (
            i, pos // 1000000, int((time.monotonic() - t0) * 1000), counter["n"]))
    msg = wait_msg(bus, Gst.MessageType.EOS, args.timeout)
    if msg is None:
        return fail("no EOS within %.0fs after the last seek" % args.timeout, 2)
    if msg.type == Gst.MessageType.ERROR:
        return fail("error before EOS: %s" % msg.parse_error()[0].message)
    pipe.set_state(Gst.State.NULL)
    print("SEEK PASS %d seeks, EOS reached" % args.count)
    return 0


if __name__ == "__main__":
    sys.exit(main())
