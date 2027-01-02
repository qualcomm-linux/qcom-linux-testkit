#!/usr/bin/env python3
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
"""Helper of the Video_V4L2_Decode_*Seek suites.

frames  <codec> <file>        print "frames N" and "idr i j k" of an elementary stream
plan    ...                   print a seeded seek plan, one command per line
target  ...                   print a key frame an IDRSeek at a given frame can verifiably target
cfg     ...                   stage an iris_v4l2_test decoder JSON with DynamicCommands
check   ...                   compare a seek decode with the plain decode, by frame MD5
users   <comm>                print "<node> <pid> <comm>" of each <comm> process holding /dev/video*
"""
import hashlib
import json
import os
import random
import re
import struct
import sys

# Frames the decoder may still hold after their input buffer came back
# (decode latency, reference and output-order buffering), on top of the
# queued input frames a seek drops. Plans space every IDRSeek this much further
# from the previous target so that its restart reaches the output. A generic
# bound: raise it only with evidence of a deeper pipeline.
OUTPUT_LATENCY_FRAMES = 8

# iris_v4l2_test prints these lines (LOGW/LOGI, --loglevel 15) in its log.
DRAIN_RE = re.compile(r"last flag for drain arrived")
POLLERR_RE = re.compile(r"V4l2Driver: poll error received")


def read_file(path):
    with open(path, "rb") as handle:
        return handle.read()


def nal_units(data, hevc):
    """Yield (nal_type, first_payload_bit) of every Annex-B NAL unit."""
    pos = 0
    size = len(data)
    while True:
        pos = data.find(b"\x00\x00\x01", pos)
        if pos < 0:
            return
        pos += 3
        if pos >= size:
            return
        if hevc:
            if pos + 2 >= size:
                return
            nal_type = (data[pos] >> 1) & 0x3F
            first = (data[pos + 2] >> 7) & 1
        else:
            if pos + 1 >= size:
                return
            nal_type = data[pos] & 0x1F
            first = (data[pos + 1] >> 7) & 1
        yield nal_type, first


def frames_annexb(data, hevc):
    total = 0
    idr = []
    for nal_type, first in nal_units(data, hevc):
        if hevc:
            vcl = nal_type < 32
            # BLA and IDR. A CRA (21) is not a seek target: its RASL
            # pictures are not decodable after a seek.
            key = 16 <= nal_type <= 20
        else:
            vcl = nal_type in (1, 5)
            key = nal_type == 5
        if not vcl or not first:
            continue
        if key:
            idr.append(total)
        total += 1
    return total, idr


def ivf_frames(data):
    pos = struct.unpack_from("<H", data, 6)[0] if len(data) >= 8 else 32
    while pos + 12 <= len(data):
        length = struct.unpack_from("<I", data, pos)[0]
        pos += 12
        yield data[pos:pos + length]
        pos += length


def frames_ivf(data, codec):
    total = 0
    idr = []
    for frame in ivf_frames(data):
        if not frame:
            continue
        first = frame[0]
        if codec == "vp9":
            key = ((first >> 3) & 1) == 0 and ((first >> 2) & 1) == 0
        else:
            key = False
            pos = 0
            while pos < len(frame):
                header = frame[pos]
                obu_type = (header >> 3) & 0xF
                pos += 2 if header & 4 else 1
                length = 0
                shift = 0
                while pos < len(frame):
                    byte = frame[pos]
                    pos += 1
                    length |= (byte & 0x7F) << shift
                    shift += 7
                    if not byte & 0x80:
                        break
                if obu_type in (3, 6) and pos < len(frame):
                    key = (frame[pos] & 0xE0) == 0
                    break
                pos += length
        if key:
            idr.append(total)
        total += 1
    return total, idr


def stream_frames(codec, path):
    data = read_file(path)
    if codec in ("h264", "hevc"):
        return frames_annexb(data, codec == "hevc")
    return frames_ivf(data, codec)


def split_ints(text):
    return [int(item) for item in text.replace(",", " ").split() if item]


def cmd_frames(args):
    total, idr = stream_frames(args[0], args[1])
    print("frames %d" % total)
    if args[0] in ("vp9", "av1"):
        head = read_file(args[1])[:32]
        if len(head) >= 16:
            print("size %d %d" % struct.unpack_from("<HH", head, 12))
    print("idr %s" % " ".join(str(i) for i in idr))
    return 0 if total else 1


def option(args, name, default=None):
    if name in args:
        return args[args.index(name) + 1]
    return default


def visible_targets(at, idr, inflight, limit):
    """Key frames an IDRSeek issued at input frame `at` may target so that the
    restart shows in the output. Up to `inflight` queued input frames before
    `at` are dropped by the OUTPUT queue STREAMOFF, so the last frame decoded
    before the seek is one of at-1-inflight .. at-1; a target in at-inflight ..
    at could continue that run seamlessly. Forward targets must stay below
    `limit`, the next command's frame, or the app never reaches that command."""
    return [k for k in idr if k < at - inflight - 1 or at < k < limit]


def cmd_target(args):
    """target --at A --idr "i j" --inflight K [--prefer first|last]
    print a visible key-frame target for one IDRSeek at input frame A"""
    at = int(option(args, "--at"))
    idr = split_ints(option(args, "--idr", ""))
    inflight = int(option(args, "--inflight", "16"))
    found = visible_targets(at, idr, inflight, 1 << 30)
    if not found:
        print("no key frame of [%s] is a visible target for a seek at frame %d with %d input frames in flight"
              % (" ".join(str(k) for k in idr), at, inflight))
        return 1
    print(found[-1] if option(args, "--prefer", "first") == "last" else found[0])
    return 0


def cmd_plan(args):
    """plan --kind random|idr --count N --seed S --frames N --idr "i j" [--fps F] [--inflight K]
    Print "<Command> <Fnum> <Value>" lines. iris_v4l2_test runs a command when
    its input frame counter equals Fnum and sets the counter to the seek
    target, so Fnum values strictly increase and every Fnum lies more than
    `inflight` + 1 + OUTPUT_LATENCY_FRAMES frames above the previous IDRSeek
    target. The first seek falls inside the first second, the last inside the
    last GOP.
    RandomSeek takes its target from the app itself (rand() % frames, seeded
    with the time in seconds), its Value is unused and set to 0. The app only
    ever waits for the lowest pending Fnum, so a target above it stops every
    later command. The random seeks after the first are therefore packed into
    the last frames of the stream, where a target below them is most likely."""
    kind = option(args, "--kind")
    count = int(option(args, "--count"))
    seed = int(option(args, "--seed"))
    total = int(option(args, "--frames"))
    idr = split_ints(option(args, "--idr", ""))
    fps = int(option(args, "--fps", "30"))
    inflight = int(option(args, "--inflight", "16"))
    rng = random.Random(seed)
    last_gop = idr[-1] if idr else 0
    first_hi = max(1, min(fps, total - 1))
    # Leave at least one decoded frame before the first seek even when all
    # queued input frames are dropped, so the output starts at frame 0.
    first_lo = min(first_hi, inflight + 2)
    first = rng.randint(first_lo, first_hi)
    last = total - 1
    if last_gop + 1 < total:
        last = rng.randint(max(last_gop + 1, first + 1), total - 1)
    if count == 1:
        positions = [first]
    elif kind != "idr":
        tail = list(range(max(first + 1, total - count), total))
        positions = [first] + tail[-(count - 1):]
    else:
        pool = list(range(first + 1, last))
        mid = sorted(rng.sample(pool, min(count - 2, len(pool))))
        positions = [first] + mid + ([last] if last > first else [])
    if kind != "idr":
        for at in positions:
            print("RandomSeek %d 0" % at)
        return 0
    floor = -1
    kept = 0
    for index, at in enumerate(positions):
        if at <= floor:
            continue
        limit = positions[index + 1] if index + 1 < len(positions) else total
        found = visible_targets(at, idr, inflight, limit)
        if not found:
            sys.stderr.write("plan: no visible key-frame target for a seek at frame %d, position dropped\n" % at)
            continue
        target = found[rng.randrange(len(found))]
        print("IDRSeek %d %d" % (at, target))
        # The next seek drops up to `inflight` frames decoded from this
        # target, keep enough of them for the restart to show.
        floor = max(at, target + inflight + 1 + OUTPUT_LATENCY_FRAMES)
        kept += 1
    return 0 if kept else 1


def cmd_cfg(args):
    """cfg BASE OUT --input P --output P --plan FILE [--width W --height H --codec NAME]
    DynamicCommands entries follow the iris_v4l2_test config parser: Id, Vtype,
    Value and Fnum. The app reads the seek value with stoi() from the string
    value, so Vtype is "String" (an "Int" value leaves that string empty)."""
    with open(args[0]) as handle:
        cfg = json.load(handle)
    cases = cfg["TestCases"]
    conf = cases[0]["TestConfigs"]
    cfg["TestCases"] = cases[:1]
    conf["InputPath"] = option(args, "--input")
    conf["Outputpath"] = option(args, "--output")
    for key, name in (("Width", "--width"), ("Height", "--height"), ("CodecName", "--codec")):
        value = option(args, name)
        if value:
            conf[key] = int(value) if key != "CodecName" else value
    conf.pop("_Outputpath_original", None)
    commands = []
    plan = option(args, "--plan")
    if plan:
        with open(plan) as handle:
            for line in handle:
                fields = line.split()
                if len(fields) != 3 or fields[0] not in ("IDRSeek", "RandomSeek"):
                    continue
                commands.append({"Id": fields[0], "Vtype": "String", "Value": str(int(fields[2])),
                                 "Fnum": int(fields[1])})
    if commands:
        conf["DynamicCommands"] = commands
    with open(args[1], "w") as handle:
        json.dump(cfg, handle, indent=2)
    return 0


def performed_seeks(path, mode):
    """Seek targets the app reports in its log, in order."""
    if mode == "idr":
        pattern = re.compile(r"seek from (-?\d+) to (-?\d+) completed")
    else:
        pattern = re.compile(r"Random seek to (-?\d+)")
    found = []
    with open(path, errors="replace") as handle:
        for line in handle:
            match = pattern.search(line)
            if match:
                found.append(int(match.group(match.lastindex)))
    return found


def app_end_markers(path):
    """Count the drain LAST buffer and poll error lines of an app log."""
    drains = pollerrs = 0
    with open(path, errors="replace") as handle:
        for line in handle:
            if DRAIN_RE.search(line):
                drains += 1
            elif POLLERR_RE.search(line):
                pollerrs += 1
    return drains, pollerrs


def cmd_users(args):
    """users COMM: print "<node> <pid> <comm>" for each process whose comm is
    COMM (cut to 15 characters) and that holds a /dev/video* node open.
    exit 0 found, 1 none."""
    want = args[0][:15]
    found = 1
    for pid in sorted((p for p in os.listdir("/proc") if p.isdigit()), key=int):
        try:
            with open("/proc/%s/comm" % pid) as handle:
                comm = handle.read().strip()
            if comm != want:
                continue
            fds = os.listdir("/proc/%s/fd" % pid)
        except OSError:
            continue
        for fd in fds:
            try:
                node = os.readlink("/proc/%s/fd/%s" % (pid, fd))
            except OSError:
                continue
            if node.startswith("/dev/video"):
                print("%s %s %s" % (node, pid, comm))
                found = 0
    return found


def frame_hashes(path, frame_size):
    hashes = []
    with open(path, "rb") as handle:
        while True:
            chunk = handle.read(frame_size)
            if not chunk:
                break
            if len(chunk) != frame_size:
                return hashes, len(chunk)
            hashes.append(hashlib.md5(chunk).hexdigest())
    return hashes, 0


def map_output(base, out):
    """Map each output frame to a baseline index, continuity first. -1: no match."""
    where = {}
    for index, digest in enumerate(base):
        where.setdefault(digest, []).append(index)
    seq = []
    prev = None
    for digest in out:
        cands = where.get(digest)
        if not cands:
            seq.append(-1)
            prev = None
            continue
        if prev is not None and prev + 1 in cands:
            prev = prev + 1
        else:
            prev = cands[0]
        seq.append(prev)
    return seq


def runs_of(seq):
    runs = []
    for pos, index in enumerate(seq):
        if index >= 0 and runs and runs[-1][2] == pos - 1 and seq[pos - 1] == index - 1:
            runs[-1][2] = pos
        elif index >= 0:
            runs.append([index, pos, pos])
        elif runs and runs[-1][0] == -1 and runs[-1][2] == pos - 1:
            runs[-1][2] = pos
        else:
            runs.append([-1, pos, pos])
    return runs


def cmd_check(args):
    """check --mode random|idr --baseline Y --out Y --frames N --idr "i j" --log APPLOG
    [--targets "K K"] [--issued N] [--frame-size BYTES]
    --frame-size is the decoded frame size from the stream dimensions; without
    it the size is the baseline size divided by the frame count, which cannot
    tell a short baseline apart. exit 0 pass, 1 fail, 3 unusable input"""
    mode = option(args, "--mode")
    total = int(option(args, "--frames"))
    idr = split_ints(option(args, "--idr", ""))
    planned = split_ints(option(args, "--targets", ""))
    issued = int(option(args, "--issued", str(len(planned))))
    done = performed_seeks(option(args, "--log"), mode)
    base_size = len(read_file(option(args, "--baseline")))
    fsize = int(option(args, "--frame-size", "0"))
    if fsize > 0:
        if base_size != fsize * total:
            print("check: baseline %d bytes is not %d frames of %d bytes (%d frames and %d bytes decoded)"
                  % (base_size, total, fsize, base_size // fsize, base_size % fsize))
            return 3
    elif total <= 0 or base_size % total:
        print("check: baseline %d bytes is not a whole number of %d frames" % (base_size, total))
        return 3
    else:
        fsize = base_size // total
    drains, pollerrs = app_end_markers(option(args, "--log"))
    base, rest = frame_hashes(option(args, "--baseline"), fsize)
    out, tail = frame_hashes(option(args, "--out"), fsize)
    print("check: mode=%s frame_size=%d baseline_frames=%d output_frames=%d trailing_bytes=%d issued=%d performed=%d"
          % (mode, fsize, len(base), len(out), tail, issued, len(done)))
    print("check: performed seek targets (app log): %s" % (" ".join(str(t) for t in done) or "none"))
    print("check: app log drain LAST buffers=%d poll errors=%d" % (drains, pollerrs))
    problems = []
    if not drains:
        why = "the app log has no drain LAST buffer (last flag for drain arrived), the decode did not reach end of stream"
        if pollerrs:
            why += "; the app stopped on 'poll error received' while streaming (iris_v4l2_test ends a decode on a transient mem2mem POLLERR)"
        problems.append(why)
    if tail:
        problems.append("output ends with a partial frame of %d bytes" % tail)
    if not out:
        problems.append("seek decode produced no frames")
        print("check: FAIL " + "; ".join(problems))
        return 1
    seq = map_output(base, out)
    runs = runs_of(seq)
    unmatched = sum(1 for index in seq if index < 0)
    starts = [run[0] for run in runs]
    print("check: runs (start_index first_out last_out): %s"
          % " ".join("%d@%d-%d" % tuple(run) for run in runs[:40]) + (" ..." if len(runs) > 40 else ""))
    print("check: unmatched_frames=%d discontinuities=%d" % (unmatched, max(0, len(runs) - 1)))
    if not done:
        problems.append("the app performed none of the %d issued seeks" % issued)
    if any(target < 0 for target in done):
        problems.append("the app reported a failed seek (target -1)")
    if starts[0] != 0:
        problems.append("output does not start at frame 0 (first run starts at %d)" % starts[0])
    if mode == "idr":
        if done != planned:
            problems.append("app performed IDR seeks to [%s], the plan issued [%s]"
                            % (" ".join(str(t) for t in done), " ".join(str(t) for t in planned)))
        if unmatched:
            problems.append("%d output frames match no reference frame" % unmatched)
        restarts = starts[1:]
        if restarts != done:
            problems.append("output restarts at frames [%s], the seeks targeted [%s] (stale, repeated or missing frames)"
                            % (" ".join(str(t) for t in restarts), " ".join(str(t) for t in done)))
        if seq[-1] != total - 1:
            problems.append("decode did not reach the last frame %d (last output maps to %d)" % (total - 1, seq[-1]))
    else:
        # A random target may be a non-key frame: the frames up to the next key
        # frame may be undecodable, so one unmatched run per seek is allowed.
        if len(runs) - 1 > 2 * len(done):
            problems.append("%d discontinuities for %d performed seeks, stale or repeated frames"
                            % (len(runs) - 1, len(done)))
        allowed = set([0] + idr + done)
        for run in runs[1:]:
            if run[0] >= 0 and run[0] not in allowed:
                problems.append("a run restarts at frame %d, neither a key frame nor a seek target (stale frames)"
                                % run[0])
                break
        last_target = done[-1] if done else -1
        if idr and last_target <= idr[-1]:
            if seq[-1] != total - 1:
                problems.append("decode did not reach the last frame %d after the last seek to %d (last output maps to %d)"
                                % (total - 1, last_target, seq[-1]))
        else:
            # No key frame follows: the frames to EOS cannot be decoded from
            # the target, so only the drain LAST buffer checked above proves
            # that the decoder consumed them to end of stream.
            print("check: last seek target %d lies after the last key frame, the frames to EOS are not compared,"
                  " end of stream is judged by the drain LAST buffer" % last_target)
    for problem in problems:
        print("check: problem: " + problem)
    print("check: %s" % ("FAIL" if problems else "PASS"))
    return 1 if problems else 0


def main():
    table = {"frames": cmd_frames, "plan": cmd_plan, "target": cmd_target, "cfg": cmd_cfg, "check": cmd_check,
             "users": cmd_users}
    if len(sys.argv) < 2 or sys.argv[1] not in table:
        print("usage: video_seek_tool.py frames|plan|target|cfg|check|users ...")
        return 2
    try:
        return table[sys.argv[1]](sys.argv[2:])
    except (OSError, ValueError, KeyError, IndexError) as exc:
        print("video_seek_tool: %s: %s" % (sys.argv[1], exc))
        return 3


if __name__ == "__main__":
    sys.exit(main())
