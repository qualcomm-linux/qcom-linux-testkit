#!/usr/bin/env python3
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
"""Minimal RFB (VNC) client and QMP helper for the KVM guest console suites.

Standard library only. Subcommands (every result is printed as key=value
lines on stdout, errors as error=... on stdout and stderr):

  freeport  print a free VNC display number N (TCP port 5900+N)
  fetch     connect, handshake, ServerInit, framebuffer update request(s)
  bench     timed connect and full-frame fetch samples
  qmp       send one QMP command to a QEMU loopback TCP QMP server

fetch exit status: 0 success, 2 handshake error, 3 empty framebuffer,
4 no update (or no change from --changed-from, or fewer --until-lit
pixels), 5 cannot connect,
6 server closed the connection (expected with --hold races and refused
exclusive clients).
"""
import argparse
import array
import codecs
import collections
import hashlib
import json
import os
import socket
import struct
import sys
import time

EXIT_HANDSHAKE = 2
EXIT_EMPTY = 3
EXIT_NOUPDATE = 4
EXIT_CONNECT = 5
EXIT_CLOSED = 6

MAX_FB_BYTES = 256 * 1024 * 1024


class RfbError(Exception):
    def __init__(self, code, message):
        Exception.__init__(self, message)
        self.code = code
        self.message = message


def emit(key, value):
    # Flushed per line: a caller polls the output file for progress.
    sys.stdout.write("%s=%s\n" % (key, value))
    sys.stdout.flush()


def now():
    return time.monotonic()


def recv_exact(sock, count, deadline):
    buf = bytearray()
    while len(buf) < count:
        left = deadline - now()
        if left <= 0:
            raise RfbError(EXIT_NOUPDATE, "timeout reading %d bytes (got %d)" % (count, len(buf)))
        sock.settimeout(left)
        try:
            chunk = sock.recv(min(count - len(buf), 1 << 20))
        except socket.timeout:
            raise RfbError(EXIT_NOUPDATE, "timeout reading %d bytes (got %d)" % (count, len(buf)))
        except (ConnectionResetError, BrokenPipeError):
            raise RfbError(EXIT_CLOSED, "connection reset after %d of %d bytes" % (len(buf), count))
        if not chunk:
            raise RfbError(EXIT_CLOSED, "server closed after %d of %d bytes" % (len(buf), count))
        buf += chunk
    return bytes(buf)


def connect(host, port, timeout):
    try:
        return socket.create_connection((host, port), timeout=timeout)
    except (OSError, socket.timeout) as exc:
        raise RfbError(EXIT_CONNECT, "cannot connect to %s:%d: %s" % (host, port, exc))


class Session(object):
    """One RFB session: handshake, ServerInit, update requests."""

    def __init__(self, host, port, timeout):
        self.timeout = timeout
        self.sock = connect(host, port, timeout)
        self.width = 0
        self.height = 0
        self.name = ""
        self.fb = None
        self.rects = 0
        self.updates = 0
        self.resizes = 0

    def close(self):
        try:
            self.sock.close()
        except OSError:
            pass

    def recv(self, count):
        return recv_exact(self.sock, count, now() + self.timeout)

    def handshake(self, version, shared, raw_version=None):
        banner = self.recv(12)
        emit("server_version", banner.decode("ascii", "replace").strip())
        if banner[:4] != b"RFB " or banner[7:8] != b".":
            raise RfbError(EXIT_HANDSHAKE, "bad server version banner %r" % banner)
        if raw_version is not None:
            self.sock.sendall(raw_version)
            return
        self.sock.sendall(("RFB 003.%03d\n" % version).encode("ascii"))
        if version == 3:
            sec = struct.unpack(">I", self.recv(4))[0]
            types = [sec]
            chosen = sec
            emit("sectypes", ",".join(str(t) for t in types))
            if sec == 0:
                raise RfbError(EXIT_HANDSHAKE, "server refused: security type 0 (invalid)")
        else:
            count = self.recv(1)[0]
            if count == 0:
                length = struct.unpack(">I", self.recv(4))[0]
                reason = self.recv(min(length, 4096)).decode("utf-8", "replace")
                raise RfbError(EXIT_HANDSHAKE, "server sent no security types: %s" % reason)
            types = list(self.recv(count))
            emit("sectypes", ",".join(str(t) for t in types))
            if 1 not in types:
                raise RfbError(EXIT_HANDSHAKE, "security type None (1) not offered: %s" % types)
            chosen = 1
            self.sock.sendall(bytes([chosen]))
        emit("security_chosen", chosen)
        if chosen != 1:
            raise RfbError(EXIT_HANDSHAKE, "security type %d needs credentials" % chosen)
        if version >= 8:
            result = struct.unpack(">I", self.recv(4))[0]
            emit("security_result", result)
            if result != 0:
                raise RfbError(EXIT_HANDSHAKE, "SecurityResult %d" % result)
        self.sock.sendall(bytes([1 if shared else 0]))
        head = self.recv(24)
        self.width, self.height = struct.unpack(">HH", head[:4])
        bpp, depth, big, true_colour = head[4], head[5], head[6], head[7]
        length = struct.unpack(">I", head[20:24])[0]
        self.name = self.recv(min(length, 4096)).decode("utf-8", "replace")
        emit("width", self.width)
        emit("height", self.height)
        emit("server_bpp", bpp)
        emit("server_depth", depth)
        emit("desktop_name", self.name)
        if self.width == 0 or self.height == 0:
            raise RfbError(EXIT_EMPTY, "ServerInit reports %dx%d" % (self.width, self.height))
        if width_too_big(self.width, self.height):
            raise RfbError(EXIT_EMPTY, "ServerInit size %dx%d is implausible" % (self.width, self.height))
        del big, true_colour

    def setup(self, encodings):
        # 32 bpp, depth 24, little endian, true colour, 8 bits per channel.
        pf = struct.pack(">BBBBHHHBBBxxx", 32, 24, 0, 1, 255, 255, 255, 16, 8, 0)
        self.sock.sendall(b"\x00\x00\x00\x00" + pf)
        self.sock.sendall(struct.pack(">BxH", 2, len(encodings)) +
                          b"".join(struct.pack(">i", e) for e in encodings))
        self.fb = bytearray(self.width * self.height * 4)

    def request(self, incremental, rect=None):
        x, y, w, h = rect if rect else (0, 0, self.width, self.height)
        self.sock.sendall(struct.pack(">BBHHHH", 3, 1 if incremental else 0, x, y, w, h))

    def read_update(self, deadline_s):
        """Read one FramebufferUpdate; apply Raw rectangles. Returns rect count.

        deadline_s bounds the wait for the first byte of a server message.
        Once a message has started, the rest of it is read with the session
        timeout, so a short wait cannot leave the stream mid-message.
        """
        first = True
        while True:
            mtype = recv_exact(self.sock, 1, now() + (deadline_s if first else self.timeout))[0]
            first = False
            deadline = now() + self.timeout
            if mtype == 0:
                break
            if mtype == 2:  # Bell
                continue
            if mtype == 1:  # SetColourMapEntries
                head = recv_exact(self.sock, 5, deadline)
                recv_exact(self.sock, struct.unpack(">H", head[3:5])[0] * 6, deadline)
                continue
            if mtype == 3:  # ServerCutText
                head = recv_exact(self.sock, 7, deadline)
                recv_exact(self.sock, struct.unpack(">I", head[3:7])[0], deadline)
                continue
            raise RfbError(EXIT_HANDSHAKE, "unknown server message type %d" % mtype)
        deadline = now() + self.timeout
        head = recv_exact(self.sock, 3, deadline)
        count = struct.unpack(">H", head[1:3])[0]
        for _ in range(count):
            x, y, w, h, enc = struct.unpack(">HHHHi", recv_exact(self.sock, 12, deadline))
            if enc == 0:
                if x + w > self.width or y + h > self.height:
                    raise RfbError(EXIT_HANDSHAKE, "rectangle %d,%d %dx%d outside %dx%d" % (
                        x, y, w, h, self.width, self.height))
                data = recv_exact(self.sock, w * h * 4, deadline)
                for row in range(h):
                    off = ((y + row) * self.width + x) * 4
                    self.fb[off:off + w * 4] = data[row * w * 4:(row + 1) * w * 4]
            elif enc == -223:  # DesktopSize pseudo-encoding: the server resized
                emit("resized", "%dx%d->%dx%d" % (self.width, self.height, w, h))
                self.width, self.height = w, h
                self.fb = bytearray(w * h * 4)
                self.resizes += 1
            else:
                raise RfbError(EXIT_HANDSHAKE, "unrequested encoding %d in update" % enc)
        self.rects += count
        self.updates += 1
        return count

    def digest(self):
        return hashlib.sha256(bytes(self.fb)).hexdigest()

    def lit(self):
        """Pixels that differ from the most frequent (background) pixel."""
        if not self.fb:
            return 0
        pixels = array.array("I", bytes(self.fb))
        return len(pixels) - collections.Counter(pixels).most_common(1)[0][1]

    def distinct(self):
        pixels = set()
        fb = bytes(self.fb)
        step = max(1, len(fb) // 4 // 200000)
        for off in range(0, len(fb) - 3, 4 * step):
            pixels.add(fb[off:off + 4])
            if len(pixels) > 255:
                break
        return len(pixels)


def width_too_big(width, height):
    return width * height * 4 > MAX_FB_BYTES


def parse_rect(text):
    parts = [int(p) for p in text.split(",")]
    if len(parts) != 4:
        raise ValueError("rect needs x,y,w,h")
    return tuple(parts)


def cmd_freeport(args):
    offset = 0 if args.plain else 5900
    for num in range(args.base, args.base + 200):
        if offset + num > 65535:
            break
        probe = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        try:
            probe.bind((args.host, offset + num))
        except OSError:
            continue
        finally:
            probe.close()
        emit("port" if args.plain else "display", num)
        return 0
    emit("error", "no free %s from %d" % ("TCP port" if args.plain else "VNC display", args.base))
    return EXIT_CONNECT


def summary(sess, started):
    emit("rects", sess.rects)
    emit("updates", sess.updates)
    emit("bytes", len(sess.fb) if sess.fb is not None else 0)
    emit("hash", sess.digest())
    emit("distinct_colours", sess.distinct())
    emit("lit_pixels", sess.lit())
    emit("resizes", sess.resizes)
    emit("elapsed_ms", int((now() - started) * 1000))


def cmd_fetch(args):
    started = now()
    sess = None
    try:
        sess = Session(args.host, args.port, args.timeout)
        raw = codecs.decode(args.version_string, "unicode_escape").encode("latin-1") if args.version_string else None
        if raw is not None:
            sess.handshake(8, args.shared, raw_version=raw)
            # A malformed or unsupported version must be answered by closing.
            sess.sock.settimeout(args.timeout)
            try:
                reply = sess.sock.recv(64)
            except socket.timeout:
                emit("closed_by_server", 0)
                raise RfbError(EXIT_NOUPDATE, "server kept the connection after version %r" % raw)
            emit("reply_hex", reply.hex())
            try:
                tail = sess.sock.recv(1)
            except (socket.timeout, OSError):
                tail = b"x"
            emit("closed_by_server", 1 if tail == b"" or reply == b"" else 0)
            return 0 if (tail == b"" or reply == b"") else EXIT_NOUPDATE
        sess.handshake(args.version, args.shared)
        encodings = [int(e) for e in args.encodings.split(",") if e != ""]
        sess.setup(encodings)
        if args.bad_msg:
            payload = bytes.fromhex(args.bad_msg)
            emit("bad_msg_hex", payload.hex())
            sess.sock.sendall(payload)
            # The server must close the connection: read (and drop any
            # in-flight server message) until EOF or the timeout.
            end = now() + args.timeout
            try:
                while now() < end:
                    sess.sock.settimeout(max(0.1, end - now()))
                    if sess.sock.recv(65536) == b"":
                        emit("closed_by_server", 1)
                        return 0
            except socket.timeout:
                pass
            except (ConnectionResetError, BrokenPipeError):
                emit("closed_by_server", 1)
                return 0
            emit("closed_by_server", 0)
            raise RfbError(EXIT_NOUPDATE, "server kept the connection after client message %s" % payload.hex())
        rect = parse_rect(args.rect) if args.rect else None
        if args.abort_after_request:
            sess.request(False, rect)
            emit("aborted", 1)
            return 0
        sess.request(False, rect)
        if sess.read_update(args.timeout) < 1:
            raise RfbError(EXIT_NOUPDATE, "FramebufferUpdate carried no rectangle")
        emit("first_update_ms", int((now() - started) * 1000))
        if args.changed_from:
            end = now() + args.wait
            while sess.digest() == args.changed_from:
                if now() >= end:
                    summary(sess, started)
                    raise RfbError(EXIT_NOUPDATE, "framebuffer hash did not change within %ds" % args.wait)
                time.sleep(args.interval)
                sess.request(False, rect)
                sess.read_update(args.timeout)
            emit("changed", 1)
        if args.until_lit:
            end = now() + args.wait
            while sess.lit() < args.until_lit:
                if now() >= end:
                    summary(sess, started)
                    raise RfbError(EXIT_NOUPDATE, "%d non-background pixels after %ds, expected at least %d" % (
                        sess.lit(), args.wait, args.until_lit))
                time.sleep(args.interval)
                sess.request(False, rect)
                sess.read_update(args.timeout)
            emit("lit_reached", 1)
        if args.hold and args.go_file:
            # Wait for the caller's start signal, so several clients can
            # connect one after another and then hold their sessions together.
            go_end = now() + args.go_wait
            while not os.path.exists(args.go_file):
                if now() >= go_end:
                    raise RfbError(EXIT_NOUPDATE, "start signal %s not given within %ds" % (args.go_file, args.go_wait))
                time.sleep(0.1)
            emit("hold_started_ms", int((now() - started) * 1000))
        if args.hold:
            end = now() + args.hold
            last = sess.digest()
            changes = 0
            try:
                while now() < end:
                    sess.request(True, rect)
                    try:
                        sess.read_update(min(args.timeout, max(1.0, end - now())))
                    except RfbError as exc:
                        if exc.code == EXIT_NOUPDATE:
                            continue
                        raise
                    cur = sess.digest()
                    if cur != last:
                        changes += 1
                        last = cur
            except RfbError as exc:
                if exc.code == EXIT_CLOSED:
                    emit("closed_by_server", 1)
                    emit("held_ms", int((now() - started) * 1000))
                    summary(sess, started)
                    return EXIT_CLOSED
                raise
            emit("fb_changes", changes)
            emit("closed_by_server", 0)
        summary(sess, started)
        return 0
    except RfbError as exc:
        emit("error", exc.message)
        sys.stderr.write("rfb_client: %s\n" % exc.message)
        return exc.code
    finally:
        if sess is not None:
            sess.close()


def cmd_bench(args):
    rows = []
    started = now()
    for idx in range(args.warmup + args.count):
        if args.budget > 0 and now() - started >= args.budget:
            emit("budget_stop", "%d of %d runs done in %.1fs" % (idx, args.warmup + args.count, now() - started))
            return EXIT_NOUPDATE
        t0 = now()
        sess = Session(args.host, args.port, args.timeout)
        try:
            sess.handshake(8, True)
            t1 = now()
            sess.setup([0, -223])
            sess.request(False)
            sess.read_update(args.timeout)
            t2 = now()
        except RfbError as exc:
            emit("error", exc.message)
            return exc.code
        finally:
            sess.close()
        fetch_ms = (t2 - t1) * 1000.0
        rate = (len(sess.fb) / 1048576.0) / max(t2 - t1, 1e-6)
        if idx >= args.warmup:
            rows.append((idx - args.warmup + 1, (t1 - t0) * 1000.0, fetch_ms, rate, len(sess.fb)))
            emit("sample", "%d connect_ms=%.1f fetch_ms=%.1f mb_s=%.1f bytes=%d" % rows[-1])
    return 0


def cmd_qmp(args):
    target = "%s:%d" % (args.host, args.port)
    sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    sock.settimeout(args.timeout)
    current = "connect"
    try:
        sock.connect((args.host, args.port))
        reader = sock.makefile("rb")
        greeting = reader.readline()
        if b"QMP" not in greeting:
            emit("error", "no QMP greeting: %r" % greeting)
            return 2
        for cmd in ("qmp_capabilities", args.cmd):
            current = cmd
            sock.sendall((json.dumps({"execute": cmd}) + "\n").encode())
            while True:
                line = reader.readline()
                if not line:
                    if cmd == "quit":
                        # QEMU may exit before its reply reaches the client.
                        emit("qmp", "closed after quit")
                        return 0
                    emit("error", "QMP closed during %s" % cmd)
                    return 2
                msg = json.loads(line.decode())
                if "event" in msg:
                    continue
                if "error" in msg:
                    emit("error", json.dumps(msg["error"]))
                    return 2
                if "return" in msg:
                    break
        emit("qmp", json.dumps(msg["return"]))
        return 0
    except (ConnectionResetError, BrokenPipeError) as exc:
        if current == "quit":
            emit("qmp", "connection reset after quit")
            return 0
        emit("error", "QMP %s during %s: %s" % (target, current, exc))
        return 2
    except (OSError, ValueError) as exc:
        emit("error", "QMP %s during %s: %s" % (target, current, exc))
        return 2
    finally:
        sock.close()


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = parser.add_subparsers(dest="cmd", required=True)

    def net(p):
        p.add_argument("--host", default="127.0.0.1")
        p.add_argument("--port", type=int, required=True)
        p.add_argument("--timeout", type=float, default=15.0)

    fp = sub.add_parser("freeport")
    fp.add_argument("--host", default="127.0.0.1")
    fp.add_argument("--base", type=int, default=21)
    fp.add_argument("--plain", action="store_true",
                    help="probe plain TCP ports from --base, not VNC displays")
    fp.set_defaults(func=cmd_freeport)

    fe = sub.add_parser("fetch")
    net(fe)
    fe.add_argument("--version", type=int, choices=(3, 7, 8), default=8)
    fe.add_argument("--version-string", default="")
    fe.add_argument("--shared", type=int, choices=(0, 1), default=1)
    fe.add_argument("--encodings", default="0,-223",
                    help="SetEncodings list (default Raw and the DesktopSize pseudo-encoding)")
    fe.add_argument("--rect", default="")
    fe.add_argument("--bad-msg", default="",
                    help="after ServerInit send these bytes (hex) as a client message; the server must disconnect")
    fe.add_argument("--abort-after-request", action="store_true")
    fe.add_argument("--changed-from", default="")
    fe.add_argument("--until-lit", type=int, default=0,
                    help="re-request until at least N pixels differ from the background (up to --wait)")
    fe.add_argument("--wait", type=int, default=30)
    fe.add_argument("--interval", type=float, default=1.0)
    fe.add_argument("--hold", type=float, default=0.0)
    fe.add_argument("--go-file", default="",
                    help="with --hold: start the hold only once this file exists")
    fe.add_argument("--go-wait", type=int, default=120,
                    help="seconds to wait for --go-file")
    fe.set_defaults(func=cmd_fetch)

    be = sub.add_parser("bench")
    net(be)
    be.add_argument("--count", type=int, default=20)
    be.add_argument("--warmup", type=int, default=3)
    be.add_argument("--budget", type=float, default=0.0,
                    help="seconds after which no new sample starts (0: no limit)")
    be.set_defaults(func=cmd_bench)

    qm = sub.add_parser("qmp")
    qm.add_argument("--host", default="127.0.0.1")
    qm.add_argument("--port", type=int, required=True)
    qm.add_argument("--cmd", required=True)
    qm.add_argument("--timeout", type=float, default=10.0)
    qm.set_defaults(func=cmd_qmp)

    args = parser.parse_args()
    try:
        return args.func(args)
    except RfbError as exc:
        emit("error", exc.message)
        return exc.code


if __name__ == "__main__":
    sys.exit(main())
