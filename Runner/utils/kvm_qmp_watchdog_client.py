#!/usr/bin/env python3
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
"""Minimal QMP client that waits for a QEMU WATCHDOG event.

Usage: kvm_qmp_watchdog_client.py SOCKET TIMEOUT_SECONDS

Prints one line per observation (EPOCH is wall-clock seconds):
  EVENT <epoch> <name> <json-data>
  WATCHDOG <epoch> <action>
  STATUS <status> running=<true|false>
  EOF <epoch>
  RESULT watchdog=<0|1> eof=<0|1>
Exit status: 0 watchdog event seen, 2 timeout without event,
3 cannot connect.

The client changes into the socket's directory and connects to the bare
name: a Unix socket path must fit sun_path (108 bytes). Deadlines use the
monotonic clock, so a wall-clock step (NTP sync) does not move them.
"""
import errno
import json
import os
import socket
import sys
import time

GRACE = 3.0


def main():
    if len(sys.argv) != 3:
        print("usage: kvm_qmp_watchdog_client.py SOCKET TIMEOUT", file=sys.stderr)
        return 64
    path = sys.argv[1]
    deadline = time.monotonic() + float(sys.argv[2])
    try:
        os.chdir(os.path.dirname(path) or ".")
    except OSError as exc:
        print("CONNECT error=%s" % exc)
        print("RESULT watchdog=0 eof=0 connect=failed")
        return 3
    name = os.path.basename(path)
    sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    connected = False
    while time.monotonic() < deadline:
        try:
            sock.connect(name)
            connected = True
            break
        except OSError as exc:
            if exc.errno not in (errno.ENOENT, errno.ECONNREFUSED):
                print("CONNECT error=%s" % exc)
                break
            time.sleep(0.2)
    if not connected:
        print("RESULT watchdog=0 eof=0 connect=failed")
        return 3
    buf = b""
    state = {"watchdog": 0, "eof": 0, "queried": 0, "wd_at": 0.0}

    def send(cmd):
        sock.sendall((json.dumps({"execute": cmd}) + "\n").encode())

    def handle(msg):
        if "event" in msg:
            now = time.time()
            print("EVENT %.3f %s %s" % (now, msg["event"],
                                        json.dumps(msg.get("data", {}))))
            if msg["event"] == "WATCHDOG":
                state["watchdog"] = 1
                state["wd_at"] = time.monotonic()
                print("WATCHDOG %.3f %s" % (now, msg.get("data", {}).get("action", "")))
        elif "return" in msg and isinstance(msg["return"], dict) and "status" in msg["return"]:
            print("STATUS %s running=%s" % (msg["return"]["status"],
                                            str(msg["return"].get("running")).lower()))

    sock.settimeout(0.5)
    try:
        sock.recv(65536)  # greeting is read below with the stream
    except OSError:
        pass
    send("qmp_capabilities")
    while time.monotonic() < deadline + GRACE:
        if state["watchdog"] and time.monotonic() > state["wd_at"] + GRACE:
            break
        if state["watchdog"] and not state["queried"] and time.monotonic() > state["wd_at"] + 1.0:
            state["queried"] = 1
            try:
                send("query-status")
            except OSError:
                pass
        if not state["watchdog"] and time.monotonic() > deadline:
            break
        try:
            data = sock.recv(65536)
        except socket.timeout:
            continue
        except OSError:
            state["eof"] = 1
            break
        if not data:
            state["eof"] = 1
            print("EOF %.3f" % time.time())
            break
        buf += data
        while b"\n" in buf:
            line, buf = buf.split(b"\n", 1)
            try:
                handle(json.loads(line))
            except ValueError:
                pass
    print("RESULT watchdog=%d eof=%d" % (state["watchdog"], state["eof"]))
    return 0 if state["watchdog"] else 2


if __name__ == "__main__":
    sys.exit(main())
