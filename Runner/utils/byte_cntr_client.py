#!/usr/bin/env python3
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
"""Reader and opener for the TMC-ETR byte-counter (byte-cntr) device node.

  read DEV --duration S [--out FILE] [--max-bytes N] [--chunk N]
           [--ready-file FILE]
      Open DEV, create --ready-file once the open succeeded, and read until
      end of file (0 bytes, the trace stopped), --max-bytes or the --duration
      deadline. A blocked read is interrupted by the deadline timer, so the
      client never hangs.
  open DEV --hold S [--ready-file FILE]
      Open DEV, hold it for S seconds, close it. Used to prove that a second
      session on the node is refused.

One "RESULT" line of key=value pairs is printed:
  bytes reads eof deadline open_errno open_err read_errno read_err
  first_ms elapsed_ms
Exit status is 0 when the node was opened, 2 when the open failed, 3 when a
read failed with an error other than the deadline.
"""
import argparse
import errno
import os
import signal
import sys
import time


class Deadline(Exception):
    pass


def _on_alarm(signum, frame):
    raise Deadline()


def _name(code):
    if not code:
        return "0"
    return errno.errorcode.get(code, str(code))


def _result(res, start):
    res["elapsed_ms"] = int((time.monotonic() - start) * 1000)
    keys = ("bytes", "reads", "eof", "deadline", "open_errno", "open_err",
            "read_errno", "read_err", "first_ms", "elapsed_ms")
    print("RESULT " + " ".join("%s=%s" % (k, res[k]) for k in keys))
    sys.stdout.flush()


def _new():
    return {"bytes": 0, "reads": 0, "eof": 0, "deadline": 0,
            "open_errno": 0, "open_err": "0", "read_errno": 0,
            "read_err": "0", "first_ms": -1, "elapsed_ms": 0}


def _touch(path):
    if path:
        with open(path, "w") as handle:
            handle.write("1\n")


def cmd_read(args):
    start = time.monotonic()
    res = _new()
    try:
        fd = os.open(args.dev, os.O_RDONLY)
    except OSError as exc:
        res["open_errno"] = exc.errno
        res["open_err"] = _name(exc.errno)
        _result(res, start)
        return 2
    out = None
    if args.out:
        out = os.open(args.out, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o644)
    _touch(args.ready_file)
    signal.signal(signal.SIGALRM, _on_alarm)
    signal.setitimer(signal.ITIMER_REAL, args.duration)
    rc = 0
    try:
        while True:
            if args.max_bytes and res["bytes"] >= args.max_bytes:
                break
            data = os.read(fd, args.chunk)
            if not data:
                res["eof"] = 1
                break
            res["reads"] += 1
            if res["first_ms"] < 0:
                res["first_ms"] = int((time.monotonic() - start) * 1000)
            res["bytes"] += len(data)
            if out is not None:
                os.write(out, data)
    except Deadline:
        res["deadline"] = 1
    except OSError as exc:
        res["read_errno"] = exc.errno
        res["read_err"] = _name(exc.errno)
        rc = 3
    finally:
        signal.setitimer(signal.ITIMER_REAL, 0)
        os.close(fd)
        if out is not None:
            os.close(out)
    _result(res, start)
    return rc


def cmd_open(args):
    start = time.monotonic()
    res = _new()
    try:
        fd = os.open(args.dev, os.O_RDONLY)
    except OSError as exc:
        res["open_errno"] = exc.errno
        res["open_err"] = _name(exc.errno)
        _result(res, start)
        return 2
    _touch(args.ready_file)
    time.sleep(args.hold)
    os.close(fd)
    _result(res, start)
    return 0


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n", 1)[0])
    sub = parser.add_subparsers(dest="cmd", required=True)
    rd = sub.add_parser("read")
    rd.add_argument("dev")
    rd.add_argument("--duration", type=float, required=True)
    rd.add_argument("--out", default="")
    rd.add_argument("--max-bytes", type=int, default=0)
    rd.add_argument("--chunk", type=int, default=65536)
    rd.add_argument("--ready-file", default="")
    rd.set_defaults(func=cmd_read)
    op = sub.add_parser("open")
    op.add_argument("dev")
    op.add_argument("--hold", type=float, required=True)
    op.add_argument("--ready-file", default="")
    op.set_defaults(func=cmd_open)
    args = parser.parse_args()
    return args.func(args)


if __name__ == "__main__":
    sys.exit(main())
