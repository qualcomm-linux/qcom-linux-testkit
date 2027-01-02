#!/usr/bin/env python3
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
"""Stream client for the decode robustness suites (python3-gi, GStreamer 1.0).

Usage: video_stream_client.py [--count N] [--seed S] [--timeout SEC] -- PIPELINE...
       video_stream_client.py --play-count [--timeout SEC] -- PIPELINE...

--play-count plays the pipeline to EOS and prints the exact number of buffers
that crossed the sink pad of the elements named "pre" (parsed access units)
and "post" (decoder output) as "COUNT pre=N post=M". Pad probes see every
buffer; the identity last-message notifications of gst-launch -v are
coalesced when several buffers arrive between two main-loop iterations, so
they cannot be used to compare counts. It prints "Got EOS from element" or
"ERROR: from element" lines like gst-launch -v. Exit 0 at EOS, 1 on a bus
error, 2 on a hang.

Seek mode:

Builds the pipeline with Gst.parse_launch, prerolls it, then performs N
flush+accurate seeks to seeded random positions in the first 90 percent of the
stream. Each seek must finish (ASYNC_DONE) within the timeout without a bus
error and buffers must flow on the element named "seeksink" afterwards. The
rest of the stream then plays to EOS with the sink unsynchronised, so the
wait does not grow with the clip length; only a stall of the timeout with no
buffer reaching the sink fails.

--assume-duration-ms MS is the clip length known to the caller (generated
clips). It is used when the pipeline cannot report a duration (tsdemux in push
mode); a demuxer that then refuses the seek exits 77 (not seekable).

Exit status: 0 pass, 1 failure, 2 timeout or hang, 77 stream has no
duration, 78 gi missing. Output is line-buffered so a killed client still
leaves its progress in the log, and a watchdog exits with status 2 and names
the phase when no progress is made for the timeout plus a grace period (a
state change to NULL can block inside a decoder). Before it exits it prints
each thread's wchan, syscall and kernel stack and the Python stacks, so the
console shows whether the hang is in a driver call or a userspace lock.
"""
import argparse
import faulthandler
import os
import random
import sys
import threading
import time

try:
    import gi
    gi.require_version("Gst", "1.0")
    from gi.repository import Gst
except (ImportError, ValueError) as exc:
    print("SEEK gi-missing: %s" % exc, flush=True)
    sys.exit(78)


PROGRESS = {"phase": "init", "t": time.monotonic()}
PIPE_REF = {"pipe": None}
GRACE = 20.0


def phase(name):
    """Record the current phase and reset the watchdog."""
    PROGRESS["phase"] = name
    PROGRESS["t"] = time.monotonic()
    print("PHASE %s" % name, flush=True)


def progress():
    """Reset the watchdog without a new phase: buffers are still flowing."""
    PROGRESS["t"] = time.monotonic()


def read_proc(path, limit=4096):
    """Return the stripped text of a /proc file, or the reason it is unreadable."""
    try:
        with open(path, "r") as handle:
            return handle.read(limit).strip()
    except OSError as exc:
        return "unreadable (%s)" % exc.strerror


def dump_elements():
    """Print the state of every pipeline element (takes no pipeline lock)."""
    pipe = PIPE_REF["pipe"]
    if pipe is None:
        return
    try:
        it = pipe.iterate_recurse()
        while True:
            res, el = it.next()
            if res != Gst.IteratorResult.OK:
                break
            _ret, cur, pend = el.get_state(0)
            print("ELEMENT %s state=%s pending=%s" % (
                el.get_name(), cur.value_nick, pend.value_nick), flush=True)
    except Exception as exc:  # diagnostics only
        print("ELEMENT dump failed: %s" % exc, flush=True)


def dump_threads():
    """Print every thread's kernel state and the Python stacks of this client.

    A thread blocked in a driver ioctl shows a syscall number and a kernel
    stack inside the driver; a userspace lock (a GStreamer mutex) shows the
    futex syscall. The Python stacks name the GStreamer call that blocked."""
    task_dir = "/proc/self/task"
    try:
        tids = sorted(os.listdir(task_dir), key=int)
    except OSError as exc:
        print("THREADS unreadable: %s" % exc.strerror, flush=True)
        tids = []
    for tid in tids:
        base = os.path.join(task_dir, tid)
        print("THREAD %s comm=%s wchan=%s syscall=%s" % (
            tid, read_proc(base + "/comm"), read_proc(base + "/wchan"),
            read_proc(base + "/syscall")), flush=True)
        for line in read_proc(base + "/stack").splitlines()[:12]:
            print("THREAD %s kstack %s" % (tid, line), flush=True)
    dump_elements()
    print("PYSTACKS", flush=True)
    sys.stdout.flush()
    faulthandler.dump_traceback(file=sys.stdout, all_threads=True)
    sys.stdout.flush()


def start_watchdog(timeout):
    """Exit 2 naming the phase when nothing progresses for timeout+GRACE."""
    def run():
        while True:
            time.sleep(0.5)
            idle = time.monotonic() - PROGRESS["t"]
            if idle > timeout + GRACE:
                print("SEEK FAIL hang: no progress for %.0fs in phase '%s'" % (
                    idle, PROGRESS["phase"]), flush=True)
                dump_threads()
                os._exit(2)
    threading.Thread(target=run, daemon=True).start()


def play_count(args):
    """Play to EOS and print exact pre/post buffer counts."""
    try:
        pipe = Gst.parse_launch(" ".join(args.pipeline))
    except Exception as exc:  # GLib.Error on a bad description
        print("ERROR: from element parse_launch: %s" % exc, flush=True)
        return 1
    counts = {"pre": 0, "post": 0}
    for name in counts:
        el = pipe.get_by_name(name)
        if el is None:
            continue

        def probe(_pad, _info, key=name):
            counts[key] += 1
            return Gst.PadProbeReturn.OK
        el.get_static_pad("sink").add_probe(Gst.PadProbeType.BUFFER, probe)
    bus = pipe.get_bus()
    phase("play")
    pipe.set_state(Gst.State.PLAYING)
    deadline = time.monotonic() + args.timeout
    rc = 2
    while time.monotonic() < deadline:
        msg = bus.timed_pop_filtered(500 * Gst.MSECOND,
                                     Gst.MessageType.EOS | Gst.MessageType.ERROR)
        if msg is None:
            continue
        if msg.type == Gst.MessageType.EOS:
            print('Got EOS from element "pipeline0".', flush=True)
            rc = 0
        else:
            err, dbg = msg.parse_error()
            print("ERROR: from element %s: %s" % (msg.src.get_name(), err.message), flush=True)
            print("Additional debug info: %s" % dbg, flush=True)
            rc = 1
        break
    if rc == 2:
        print("PLAY FAIL no EOS within %.0fs" % args.timeout, flush=True)
    phase("teardown")
    pipe.set_state(Gst.State.NULL)
    print("COUNT pre=%d post=%d" % (counts["pre"], counts["post"]), flush=True)
    return rc


def wait_msg(bus, types, timeout):
    """Return the first message of the given types, or None on timeout."""
    return bus.timed_pop_filtered(int(timeout * Gst.SECOND),
                                  types | Gst.MessageType.ERROR)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--count", type=int, default=10)
    ap.add_argument("--seed", type=int, default=1)
    ap.add_argument("--timeout", type=float, default=30)
    ap.add_argument("--play-count", action="store_true")
    ap.add_argument("--assume-duration-ms", type=int, default=0)
    ap.add_argument("pipeline", nargs="+")
    args = ap.parse_args()

    Gst.init(None)
    start_watchdog(args.timeout)
    if args.play_count:
        return play_count(args)
    try:
        pipe = Gst.parse_launch(" ".join(args.pipeline))
    except Exception as exc:  # GLib.Error on a bad description
        print("SEEK FAIL parse_launch: %s" % exc, flush=True)
        return 1
    PIPE_REF["pipe"] = pipe
    bus = pipe.get_bus()
    sink = pipe.get_by_name("seeksink")
    counter = {"n": 0}
    if sink is not None:
        def probe(_pad, _info):
            counter["n"] += 1
            return Gst.PadProbeReturn.OK
        sink.get_static_pad("sink").add_probe(Gst.PadProbeType.BUFFER, probe)

    def fail(text, code=1):
        print("SEEK FAIL %s" % text, flush=True)
        pipe.set_state(Gst.State.NULL)
        return code

    phase("preroll")
    pipe.set_state(Gst.State.PAUSED)
    msg = wait_msg(bus, Gst.MessageType.ASYNC_DONE, args.timeout)
    if msg is None:
        return fail("preroll timeout after %.0fs" % args.timeout, 2)
    if msg.type == Gst.MessageType.ERROR:
        return fail("preroll error: %s" % msg.parse_error()[0].message)
    ok, duration = pipe.query_duration(Gst.Format.TIME)
    assumed = False
    if not ok or duration <= 0:
        if args.assume_duration_ms <= 0:
            pipe.set_state(Gst.State.NULL)
            print("SEEK no-duration", flush=True)
            return 77
        duration = args.assume_duration_ms * 1000000
        assumed = True
        print("SEEK no duration reported, using caller length %dms" % args.assume_duration_ms, flush=True)
    print("SEEK duration_ms=%d count=%d seed=%d" % (duration // 1000000, args.count, args.seed), flush=True)
    rnd = random.Random(args.seed)
    phase("to-playing")
    pipe.set_state(Gst.State.PLAYING)
    ret, cur, pend = pipe.get_state(int(args.timeout * Gst.SECOND))
    print("SEEK state after PLAYING request: ret=%s current=%s pending=%s" % (
        ret.value_nick, cur.value_nick, pend.value_nick), flush=True)
    if ret == Gst.StateChangeReturn.FAILURE:
        return fail("pipeline failed to reach PLAYING before the first seek")
    flags = Gst.SeekFlags.FLUSH | Gst.SeekFlags.ACCURATE
    for i in range(1, args.count + 1):
        pos = int(rnd.random() * 0.9 * duration)
        before = counter["n"]
        phase("seek %d" % i)
        t0 = time.monotonic()
        print("SEEK %d calling seek_simple pos_ms=%d" % (i, pos // 1000000), flush=True)
        if not pipe.seek_simple(Gst.Format.TIME, flags, pos):
            if assumed:
                pipe.set_state(Gst.State.NULL)
                print("SEEK demuxer refused a seek without a reported duration", flush=True)
                return 77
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
            i, pos // 1000000, int((time.monotonic() - t0) * 1000), counter["n"]), flush=True)
    phase("eos")
    # The rest of the clip plays out as fast as it decodes, so a clip longer
    # than the timeout is not mistaken for a hang; buffers that keep reaching
    # the sink count as progress, only a stall of the timeout fails.
    if sink is not None:
        sink.set_property("sync", False)
        print("SEEK play-out to EOS unsynchronised", flush=True)
    last_n, last_t = counter["n"], time.monotonic()
    msg = None
    while msg is None:
        msg = bus.timed_pop_filtered(500 * Gst.MSECOND,
                                     Gst.MessageType.EOS | Gst.MessageType.ERROR)
        if msg is not None:
            break
        if counter["n"] != last_n:
            last_n, last_t = counter["n"], time.monotonic()
            progress()
        elif time.monotonic() - last_t > args.timeout:
            return fail("no EOS and no buffer for %.0fs after the last seek (buffers=%d)" % (
                args.timeout, counter["n"]), 2)
    if msg.type == Gst.MessageType.ERROR:
        return fail("error before EOS: %s" % msg.parse_error()[0].message)
    pipe.set_state(Gst.State.NULL)
    print("SEEK PASS %d seeks, EOS reached" % args.count, flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
