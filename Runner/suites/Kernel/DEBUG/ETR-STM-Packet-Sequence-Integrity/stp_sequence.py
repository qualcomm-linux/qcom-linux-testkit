#!/usr/bin/env python3
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
"""Decode a MIPI STPv2 byte stream and check numbered STM messages.

Input: one de-formatted STM byte per line in decimal (the output of
coresight_frame_decode for the STM trace ID). The STPv2 packet set follows
the decoder in OpenCSD decoder/source/stm/trc_pkt_proc_stm.cpp: nibbles are
read low nibble first, a stream is in sync after an ASYNC (21 F nibbles and a
0 nibble), and data packets D4..D64 (with marker and timestamp variants)
carry the payload of the current master and channel.

The payload of each master/channel is searched for messages
"<prefix><zero padded number>\n". Exit status: 0 every number 1..N arrived
exactly once and in order, 1 a lost, duplicated, reordered or corrupt
message, 2 the stream cannot be decoded (no ASYNC or no message found).
"""
import argparse
import re
import sys


class StpError(Exception):
    pass


def nibbles_of(data):
    out = []
    for b in data:
        out.append(b & 0xF)
        out.append((b >> 4) & 0xF)
    return out


def find_async(nib, start=0):
    run = 0
    i = start
    n = len(nib)
    while i < n:
        if nib[i] == 0xF:
            run += 1
        else:
            if nib[i] == 0 and run >= 21:
                return i + 1 - 22 if i + 1 - 22 >= start else start
            run = 0
        i += 1
    return -1


class Decoder(object):
    def __init__(self, nib):
        self.nib = nib
        self.pos = 0
        self.master = 0
        self.channel = 0
        self.events = []  # (master, channel, value, nbytes, marker)
        self.stats = {"async": 0, "packets": 0, "merr": 0, "gerr": 0,
                      "bad": 0, "timestamps": 0, "flags": 0, "markers": 0}

    def take(self, count):
        if self.pos + count > len(self.nib):
            raise IndexError("truncated")
        val = 0
        for k in range(count):
            val = (val << 4) | self.nib[self.pos + k]
        self.pos += count
        return val

    def timestamp(self):
        size = self.take(1)
        if size == 0xF:
            raise StpError("invalid timestamp size 0xF")
        if size == 0xD:
            size = 14
        elif size == 0xE:
            size = 16
        self.take(size)
        self.stats["timestamps"] += 1

    def data(self, nbytes, nnib, marker, ts):
        val = self.take(nnib)
        if ts:
            self.timestamp()
        if marker:
            self.stats["markers"] += 1
        self.events.append((self.master, self.channel, val, nbytes, marker))

    def packet(self):
        h = self.take(1)
        if h == 0x0:
            return
        if h == 0x1:
            self.master = self.take(2)
            self.channel = 0
        elif h == 0x2:
            self.take(2)
            self.channel = 0
            self.stats["merr"] += 1
        elif h == 0x3:
            self.channel = self.take(2)
        elif h in (0x4, 0x5, 0x6, 0x7):
            self.data(1 << (h - 4), 2 << (h - 4), False, False)
        elif h in (0x8, 0x9, 0xA, 0xB):
            self.data(1 << (h - 8), 2 << (h - 8), True, True)
        elif h == 0xC:
            self.data(0, 1, False, False)
        elif h == 0xD:
            self.data(0, 1, True, True)
        elif h == 0xE:
            self.timestamp()
            self.stats["flags"] += 1
        else:
            self.ext()
        self.stats["packets"] += 1

    def ext(self):
        x = self.take(1)
        if x == 0x0:
            y = self.take(1)
            if y == 0x0:
                self.take(1)
            elif y == 0x1:
                self.timestamp()
            elif y == 0x6:
                self.take(2)
            elif y == 0x7:
                self.take(2)
                self.timestamp()
            elif y == 0x8:
                self.take(8)
            else:
                raise StpError("reserved header F0%X" % y)
        elif x == 0x2:
            self.take(2)
            self.master = 0
            self.stats["gerr"] += 1
        elif x == 0x3:
            self.channel = self.take(4)
        elif x in (0x4, 0x5, 0x6, 0x7):
            self.data(1 << (x - 4), 2 << (x - 4), False, True)
        elif x in (0x8, 0x9, 0xA, 0xB):
            self.data(1 << (x - 8), 2 << (x - 8), True, False)
        elif x == 0xC:
            self.data(0, 1, False, True)
        elif x == 0xD:
            self.data(0, 1, True, False)
        elif x == 0xE:
            self.stats["flags"] += 1
        elif x == 0xF:
            while self.pos < len(self.nib) and self.nib[self.pos] == 0xF:
                self.pos += 1
            if self.pos < len(self.nib) and self.nib[self.pos] == 0:
                self.pos += 1
            self.stats["async"] += 1
        else:
            raise StpError("reserved header F%X" % x)

    def run(self):
        start = find_async(self.nib)
        if start < 0:
            return False
        self.pos = start
        while self.pos < len(self.nib):
            save = self.pos
            try:
                self.packet()
            except IndexError:
                self.pos = len(self.nib)
            except StpError:
                self.stats["bad"] += 1
                nxt = find_async(self.nib, save + 1)
                if nxt < 0:
                    break
                self.pos = nxt
        return True


def payload_streams(events, order):
    streams = {}
    for master, channel, val, nbytes, _ in events:
        if nbytes == 0:
            continue
        raw = val.to_bytes(nbytes, "big")
        if order == "le":
            raw = raw[::-1]
        streams.setdefault((master, channel), bytearray()).extend(raw)
    return streams


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("stream")
    ap.add_argument("--count", type=int, required=True)
    ap.add_argument("--prefix", default="testkit-stm-message-")
    ap.add_argument("--digits", type=int, default=11)
    ap.add_argument("--wrapped", action="store_true",
                    help="the capture filled the largest ETR buffer; a cut first message is then expected")
    args = ap.parse_args()
    with open(args.stream) as fh:
        data = bytes(int(t) & 0xFF for t in fh.read().split())
    print("stream: %d bytes" % len(data))
    dec = Decoder(nibbles_of(data))
    if not dec.run():
        print("result=nodecode reason=no STP ASYNC (21 F nibbles and a 0) in the stream")
        return 2
    print("stp: %s" % " ".join("%s=%d" % kv for kv in sorted(dec.stats.items())))
    pre = re.escape(args.prefix.encode())
    pat = re.compile(pre + rb"(\d{%d})\n" % args.digits)
    best = None
    for order in ("be", "le"):
        streams = payload_streams(dec.events, order)
        for key, buf in streams.items():
            found = [int(m.group(1)) for m in pat.finditer(bytes(buf))]
            marks = bytes(buf).count(args.prefix.encode())
            if best is None or len(found) > len(best[3]):
                best = (order, key, marks, found, bytes(buf))
    if best is None or not best[3]:
        print("result=nodecode reason=no %s message in %d data packets" %
              (args.prefix, len(dec.events)))
        return 2
    order, key, marks, found, rawbuf = best
    seen = {}
    for n in found:
        seen[n] = seen.get(n, 0) + 1
    want = range(1, args.count + 1)
    lost = [n for n in want if n not in seen]
    dups = sorted(n for n, c in seen.items() if c > 1)
    extra = sorted(n for n in seen if n < 1 or n > args.count)
    ooo = 0
    prev = 0
    first = None
    for n in found:
        if n <= prev:
            ooo += 1
            if first is None:
                first = n
        prev = max(prev, n) if n > prev else prev
    corrupt = marks - len(found)
    # A wrapped capture starts mid-stream: the oldest message can be cut, so
    # an unmatched prefix hit at the first position of the payload is a
    # truncated head, not corruption. Only applied when run.sh reports a wrap.
    if corrupt > 0 and args.wrapped:
        first_hit = rawbuf.find(args.prefix.encode())
        if first_hit >= 0 and not pat.match(rawbuf, first_hit):
            corrupt -= 1
            print("truncated_head_message=1 offset=%d (not counted as corrupt)" % first_hit)
    print("channel: master=%d channel=%d byte_order=%s messages=%d prefix_hits=%d"
          % (key[0], key[1], order, len(found), marks))
    print("expected=%d seen_unique=%d lost=%d duplicated=%d out_of_order=%d corrupt=%d unexpected=%d"
          % (args.count, len(seen), len(lost), len(dups), ooo, corrupt, len(extra)))
    if lost:
        print("lost_numbers=%s%s" % (",".join(str(n) for n in lost[:20]),
                                     ",..." if len(lost) > 20 else ""))
    if dups:
        print("duplicated_numbers=%s" % ",".join(str(n) for n in dups[:20]))
    if first is not None:
        print("first_out_of_order=%d" % first)
    if lost and lost == list(range(1, len(lost) + 1)) and not dups and not ooo:
        print("result=prefix_lost first_kept=%d" % (len(lost) + 1))
        return 3
    if lost or dups or ooo or corrupt or extra:
        print("result=violation")
        return 1
    print("result=ok")
    return 0


if __name__ == "__main__":
    sys.exit(main())
