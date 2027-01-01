#!/usr/bin/env python3
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
"""Replay generated pcap frame sets out of kernel TAP interfaces and read them back.

generate: build the frame sets as classic pcap files (Ethernet link type).
replay:   create TAP interfaces on /dev/net/tun, transmit every pcap record out of
          each interface (tcpreplay or a PF_PACKET socket, the path tcpreplay uses)
          and require every frame back on the owning TAP file descriptor, byte for
          byte, in order and once, with the interface counters matching.
"""

import argparse
import errno
import fcntl
import hashlib
import os
import re
import select
import socket
import struct
import subprocess
import sys
import threading
import time

TUNSETIFF = 0x400454CA
IFF_TAP = 0x0002
IFF_NO_PI = 0x1000
PCAP_MAGIC = 0xA1B2C3D4
LINKTYPE_ETHERNET = 1
TS_BASE = 1700000000
SETS_ORDER = (
    "tcp_basic", "tcp_data", "udp_packet", "icmp_ping", "fragmented", "tcp_rst",
    "tcp_full_cycle", "dns_query_response", "bad_tcp_flags", "tcp_multistream",
    "false_positive_noise", "false_positive_overlap", "false_positive_icmp_flood",
    "min_frame", "max_frame", "vlan_tagged", "ipv6_udp",
)
EXIT_PASS, EXIT_FAIL, EXIT_UNSUPPORTED, EXIT_USAGE = 0, 1, 2, 3


def log(msg):
    sys.stdout.write(msg + "\n")
    sys.stdout.flush()


# ---------------------------------------------------------------- frame builder
def csum16(data):
    if len(data) % 2:
        data += b"\0"
    total = sum(struct.unpack("!%dH" % (len(data) // 2), data))
    while total >> 16:
        total = (total & 0xFFFF) + (total >> 16)
    return (~total) & 0xFFFF


def ip4(addr):
    return socket.inet_aton(addr)


def mac(text):
    return bytes(int(part, 16) for part in text.split(":"))


class Builder:
    """Frames for one TAP: the source and destination MACs carry its index."""

    def __init__(self, tap_index, mtu):
        self.dst = mac("02:54:4b:%02x:00:01" % tap_index)
        self.src = mac("02:54:4b:%02x:00:02" % tap_index)
        self.mtu = mtu
        self.ip_id = 0x100 + tap_index * 0x1000

    def eth(self, ethertype, payload, vlan=None):
        head = self.dst + self.src
        if vlan is not None:
            head += struct.pack("!HH", 0x8100, vlan)
        frame = head + struct.pack("!H", ethertype) + payload
        if len(frame) < 60:
            frame += b"\0" * (60 - len(frame))
        return frame

    def ipv4(self, src, dst, proto, payload, flags_frag=0, ident=None):
        if ident is None:
            self.ip_id = (self.ip_id + 1) & 0xFFFF
            ident = self.ip_id
        head = struct.pack("!BBHHHBBH4s4s", 0x45, 0, 20 + len(payload), ident,
                           flags_frag, 64, proto, 0, ip4(src), ip4(dst))
        head = head[:10] + struct.pack("!H", csum16(head)) + head[12:]
        return head + payload

    @staticmethod
    def l4_csum(src, dst, proto, segment):
        pseudo = ip4(src) + ip4(dst) + struct.pack("!BBH", 0, proto, len(segment))
        return csum16(pseudo + segment)

    def tcp(self, src, dst, sport, dport, flags, seq, ack=0, data=b"", force_csum=None):
        flag_bits = {"F": 0x01, "S": 0x02, "R": 0x04, "P": 0x08, "A": 0x10, "U": 0x20}
        bits = 0
        for flag in flags:
            bits |= flag_bits[flag]
        seg = struct.pack("!HHIIBBHHH", sport, dport, seq, ack, 5 << 4, bits, 8192, 0, 0) + data
        value = force_csum if force_csum is not None else self.l4_csum(src, dst, 6, seg)
        seg = seg[:16] + struct.pack("!H", value) + seg[18:]
        return self.eth(0x0800, self.ipv4(src, dst, 6, seg))

    def udp_segment(self, src, dst, sport, dport, data):
        seg = struct.pack("!HHHH", sport, dport, 8 + len(data), 0) + data
        value = self.l4_csum(src, dst, 17, seg) or 0xFFFF
        return seg[:6] + struct.pack("!H", value) + seg[8:]

    def udp(self, src, dst, sport, dport, data, vlan=None):
        return self.eth(0x0800, self.ipv4(src, dst, 17, self.udp_segment(src, dst, sport, dport, data)),
                        vlan=vlan)

    def icmp_echo(self, src, dst, kind, ident, seq, data):
        msg = struct.pack("!BBHHH", kind, 0, 0, ident, seq) + data
        msg = msg[:2] + struct.pack("!H", csum16(msg)) + msg[4:]
        return self.eth(0x0800, self.ipv4(src, dst, 1, msg))


def dns_name(name):
    out = b""
    for label in name.split("."):
        out += struct.pack("!B", len(label)) + label.encode()
    return out + b"\0"


def frame_sets(tap_index, mtu):
    """Return {set name: [frame bytes]} for one TAP."""
    b = Builder(tap_index, mtu)
    peer, local = "10.0.0.2", "10.0.0.1"
    get = b"GET / HTTP/1.1\r\nHost: test\r\n\r\n"
    sets = {}
    sets["tcp_basic"] = [
        b.tcp(peer, local, 12345, 80, "S", 1000),
        b.tcp(local, peer, 80, 12345, "SA", 2000, 1001),
        b.tcp(peer, local, 12345, 80, "A", 1001, 2001),
    ]
    sets["tcp_data"] = [b.tcp(peer, local, 12345, 80, "PA", 1, 1, get)]
    sets["udp_packet"] = [b.udp(peer, local, 1234, 1234, b"hello")]
    sets["icmp_ping"] = [
        b.icmp_echo(peer, local, 8, 0x4b54, 1, b"ping"),
        b.icmp_echo(local, peer, 0, 0x4b54, 1, b"pong"),
    ]
    # 3000 bytes of UDP data split in 496-byte IPv4 fragments (multiple of 8).
    whole = b.udp_segment(peer, local, 1111, 2222, b"X" * 3000)
    b.ip_id = (b.ip_id + 1) & 0xFFFF
    frag_id, frags, offset = b.ip_id, [], 0
    while offset < len(whole):
        chunk = whole[offset:offset + 496]
        more = 0x2000 if offset + len(chunk) < len(whole) else 0
        frags.append(b.eth(0x0800, b.ipv4(peer, local, 17, chunk, more | (offset // 8), frag_id)))
        offset += len(chunk)
    sets["fragmented"] = frags
    sets["tcp_rst"] = [b.tcp(peer, local, 12345, 80, "R", 1234)]
    sets["tcp_full_cycle"] = [
        b.tcp(peer, local, 12345, 80, "S", 1000),
        b.tcp(local, peer, 80, 12345, "SA", 2000, 1001),
        b.tcp(peer, local, 12345, 80, "A", 1001, 2001),
        b.tcp(peer, local, 12345, 80, "PA", 1001, 2001, get),
        b.tcp(local, peer, 80, 12345, "PA", 2001, 1001 + len(get), b"HTTP/1.1 200 OK\r\n\r\nHi!"),
        b.tcp(peer, local, 12345, 80, "FA", 1001 + len(get), 2024),
        b.tcp(local, peer, 80, 12345, "FA", 2024, 1002 + len(get)),
        b.tcp(peer, local, 12345, 80, "A", 1002 + len(get), 2025),
    ]
    question = dns_name("example.com") + struct.pack("!HH", 1, 1)
    query = struct.pack("!HHHHHH", 0xAAAA, 0x0100, 1, 0, 0, 0) + question
    answer = struct.pack("!HHHIH", 0xC00C, 1, 1, 60, 4) + ip4("93.184.216.34")
    reply = struct.pack("!HHHHHH", 0xAAAA, 0x8180, 1, 1, 0, 0) + question + answer
    sets["dns_query_response"] = [
        b.udp(peer, "8.8.8.8", 1234, 53, query),
        b.udp("8.8.8.8", peer, 53, 1234, reply),
    ]
    # FIN+PSH+URG with a deliberately wrong checksum: a TAP carries it unchanged.
    sets["bad_tcp_flags"] = [b.tcp(peer, local, 1234, 80, "FPU", 1000, force_csum=0xFFFF)]
    multi = []
    for i in range(3):
        sport = 10000 + i
        multi += [
            b.tcp(peer, local, sport, 80, "S", 1000 + i),
            b.tcp(peer, local, sport, 80, "A", 1001 + i, 2001 + i),
            b.tcp(peer, local, sport, 80, "PA", 1001 + i, 2001 + i, ("GET /stream%d" % i).encode()),
        ]
    sets["tcp_multistream"] = multi
    sets["false_positive_noise"] = [
        b.udp("192.168.0.%d" % (i + 10), local, 1234 + i, 5678, b"NOISE") for i in range(10)
    ]
    sets["false_positive_overlap"] = [
        b.tcp("10.0.0.%d" % (i + 3), local, 1000 + i, 80, "PA", 42 + i, 1, ("benign%d" % i).encode())
        for i in range(3)
    ]
    sets["false_positive_icmp_flood"] = [
        b.icmp_echo("1.2.3.4", local, 8, 0x4b54, i, b"flood") for i in range(20)
    ]
    # ARP request: 42 bytes padded to the 60-byte Ethernet minimum.
    arp = struct.pack("!HHBBH6s4s6s4s", 1, 0x0800, 6, 4, 1, b.src, ip4(peer), b"\0" * 6, ip4(local))
    sets["min_frame"] = [b.eth(0x0806, arp)]
    # IPv4 datagram of exactly the MTU: the largest frame the TAP takes.
    sets["max_frame"] = [b.udp(peer, local, 4000, 4001, b"M" * (mtu - 28))]
    sets["vlan_tagged"] = [b.udp(peer, local, 4100, 4101, b"vlan100", vlan=100)]
    src6 = socket.inet_pton(socket.AF_INET6, "fd00::2")
    dst6 = socket.inet_pton(socket.AF_INET6, "fd00::1")
    data6 = b"ipv6 payload"
    seg6 = struct.pack("!HHHH", 4200, 4201, 8 + len(data6), 0) + data6
    pseudo6 = src6 + dst6 + struct.pack("!IxxxB", len(seg6), 17)
    seg6 = seg6[:6] + struct.pack("!H", csum16(pseudo6 + seg6) or 0xFFFF) + seg6[8:]
    head6 = struct.pack("!IHBB", 6 << 28, len(seg6), 17, 64) + src6 + dst6
    sets["ipv6_udp"] = [b.eth(0x86DD, head6 + seg6)]
    return sets


def write_pcap(path, frames):
    with open(path, "wb") as handle:
        handle.write(struct.pack("<IHHiIII", PCAP_MAGIC, 2, 4, 0, 0, 65535, LINKTYPE_ETHERNET))
        for index, frame in enumerate(frames):
            usec = index * 1000
            handle.write(struct.pack("<IIII", TS_BASE + usec // 1000000, usec % 1000000,
                                     len(frame), len(frame)))
            handle.write(frame)


def read_pcap(path):
    with open(path, "rb") as handle:
        data = handle.read()
    if len(data) < 24:
        raise ValueError("%s: short pcap header" % path)
    magic = struct.unpack("<I", data[:4])[0]
    if magic == PCAP_MAGIC:
        order = "<"
    elif magic == 0xD4C3B2A1:
        order = ">"
    else:
        raise ValueError("%s: not a classic pcap (magic 0x%08x)" % (path, magic))
    link = struct.unpack(order + "I", data[20:24])[0]
    if link != LINKTYPE_ETHERNET:
        raise ValueError("%s: link type %d, Ethernet (1) is required" % (path, link))
    frames, pos = [], 24
    while pos < len(data):
        if pos + 16 > len(data):
            raise ValueError("%s: truncated record header at %d" % (path, pos))
        incl, orig = struct.unpack(order + "II", data[pos + 8:pos + 16])
        if incl != orig or pos + 16 + incl > len(data):
            raise ValueError("%s: truncated record at %d (incl %d orig %d)" % (path, pos, incl, orig))
        frames.append(data[pos + 16:pos + 16 + incl])
        pos += 16 + incl
    return frames


def cmd_generate(args):
    os.makedirs(args.out, exist_ok=True)
    for tap in range(args.taps):
        sets = frame_sets(tap, args.mtu)
        for name in SETS_ORDER:
            frames = sets[name]
            path = os.path.join(args.out, "tap%d-%s.pcap" % (tap, name))
            write_pcap(path, frames)
            digest = hashlib.sha256(b"".join(frames)).hexdigest()[:16]
            log("PCAP tap=%d set=%s frames=%d bytes=%d sizes=%d..%d sha256=%s file=%s" % (
                tap, name, len(frames), sum(len(f) for f in frames),
                min(len(f) for f in frames), max(len(f) for f in frames), digest, path))
    return EXIT_PASS


# ---------------------------------------------------------------- TAP handling
def sysfs_stat(ifname, name):
    with open("/sys/class/net/%s/statistics/%s" % (ifname, name)) as handle:
        return int(handle.read().strip())


def read_text(path):
    try:
        with open(path) as handle:
            return handle.read().strip()
    except OSError:
        return ""


def run_cmd(argv, timeout=30):
    log("CMD " + " ".join(argv))
    try:
        proc = subprocess.run(argv, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, check=False,
                              timeout=timeout)
    except subprocess.TimeoutExpired as exc:
        text = (exc.output or b"").decode("utf-8", "replace").strip()
        for line in text.splitlines():
            log("  | " + line)
        log("  | timed out after %ds" % timeout)
        return 124, text
    except OSError as exc:  # not executable, wrong ISA, missing interpreter
        log("  | cannot run %s: %s" % (argv[0], exc))
        return 126, "cannot run %s: %s" % (argv[0], exc)
    text = proc.stdout.decode("utf-8", "replace").strip()
    for line in text.splitlines():
        log("  | " + line)
    return proc.returncode, text


class Tap:
    def __init__(self, index, ifname, addr):
        self.index = index
        self.ifname = ifname
        self.addr = addr
        self.fd = None

    def open(self):
        self.fd = os.open("/dev/net/tun", os.O_RDWR | os.O_NONBLOCK)
        ifr = struct.pack("16sH", self.ifname.encode(), IFF_TAP | IFF_NO_PI)
        result = fcntl.ioctl(self.fd, TUNSETIFF, ifr)
        self.ifname = result[:16].split(b"\0", 1)[0].decode()
        # Keep the kernel's own IPv6 autoconfiguration traffic off the TAP.
        v6 = "/proc/sys/net/ipv6/conf/%s/disable_ipv6" % self.ifname
        if os.path.exists(v6):
            try:
                with open(v6, "w") as handle:
                    handle.write("1")
            except OSError as exc:
                log("TAP %s: cannot disable IPv6 (%s), kernel IPv6 frames are reported as foreign" % (
                    self.ifname, exc))
        rc, _ = run_cmd(["ip", "link", "set", "dev", self.ifname, "up"])
        if rc != 0:
            raise OSError(errno.EIO, "ip link set %s up failed" % self.ifname)
        if self.addr:
            rc, _ = run_cmd(["ip", "addr", "add", self.addr, "dev", self.ifname])
            if rc != 0:
                raise OSError(errno.EIO, "ip addr add %s failed" % self.addr)
        log("TAP index=%d ifname=%s mtu=%s address=%s operstate=%s flags=%s tx_queue_len=%s" % (
            self.index, self.ifname, read_text("/sys/class/net/%s/mtu" % self.ifname),
            read_text("/sys/class/net/%s/address" % self.ifname),
            read_text("/sys/class/net/%s/operstate" % self.ifname),
            read_text("/sys/class/net/%s/flags" % self.ifname),
            read_text("/sys/class/net/%s/tx_queue_len" % self.ifname)))

    def drain(self):
        frames = []
        while True:
            try:
                frames.append(os.read(self.fd, 65536))
            except BlockingIOError:
                return frames

    def stats(self):
        return {key: sysfs_stat(self.ifname, key)
                for key in ("tx_packets", "tx_bytes", "tx_dropped", "tx_errors")}

    def close(self):
        if self.fd is not None:
            os.close(self.fd)
            self.fd = None


def engine_packet(ifname, frames):
    sock = socket.socket(socket.AF_PACKET, socket.SOCK_RAW, 0)
    try:
        sock.bind((ifname, 0))
        sent = 0
        for frame in frames:
            if sock.send(frame) != len(frame):
                return False, "short PF_PACKET send after %d frames" % sent
            sent += 1
        return True, "PF_PACKET sent=%d" % sent
    except OSError as exc:
        return False, "PF_PACKET send failed: %s" % exc
    finally:
        sock.close()


TCPREPLAY_STAT = re.compile(r"^\s*(Successful|Failed|Truncated) packets:\s*(\d+)", re.M)


def engine_tcpreplay(ifname, pcap, expected, timeout):
    rc, text = run_cmd(["tcpreplay", "--intf1=%s" % ifname, pcap], timeout)
    stats = {key: int(val) for key, val in TCPREPLAY_STAT.findall(text)}
    if rc != 0:
        return False, "tcpreplay exit %d%s" % (rc, (": " + text.splitlines()[-1]) if text else "")
    if stats.get("Successful") != expected or stats.get("Failed", -1) != 0 or stats.get("Truncated", -1) != 0:
        return False, "tcpreplay counters %s, expected Successful=%d Failed=0 Truncated=0" % (stats, expected)
    return True, "tcpreplay Successful=%d Failed=0 Truncated=0" % expected


def describe(frame):
    ethertype = struct.unpack("!H", frame[12:14])[0] if len(frame) >= 14 else 0
    src = ":".join("%02x" % octet for octet in bytearray(frame[6:12]))
    return "len=%d type=0x%04x src=%s" % (len(frame), ethertype, src)


def judge(expected, received, owners, tap_index):
    """Compare the frames read from one TAP with the frames sent on it."""
    problems, ours, foreign = [], [], []
    for frame in received:
        if frame in owners.get(tap_index, ()):
            ours.append(frame)
            continue
        owner = [t for t, set_frames in owners.items() if t != tap_index and frame in set_frames]
        if owner:
            problems.append("frame of tap%d delivered on tap%d (%s)" % (owner[0], tap_index, describe(frame)))
            continue
        prefix = [i for i, f in enumerate(expected) if frame and f.startswith(frame) and frame != f]
        if prefix:
            problems.append("frame %d truncated to %d of %d bytes" % (prefix[0], len(frame), len(expected[prefix[0]])))
        foreign.append(frame)
    if ours != expected:
        missing = [i for i, f in enumerate(expected) if f not in ours]
        dups = len(ours) - len(set(ours)) if len(set(expected)) == len(expected) else 0
        if missing:
            problems.append("missing frames %s of %d" % (missing[:10], len(expected)))
        elif len(ours) > len(expected) or dups:
            problems.append("%d frames read for %d sent (duplicates)" % (len(ours), len(expected)))
        else:
            problems.append("frames read back out of order")
    return problems, ours, foreign


def classify_late(frames, origin, tap_index):
    """Sort frames read after a set was judged: (problems, kernel-originated foreign count).

    A frame of this TAP arriving late is a duplicate or a late delivery of the named set, and a
    frame of another TAP is a cross-delivery. Only frames no TAP sent are foreign (kernel traffic).
    """
    problems, foreign = [], 0
    for frame in frames:
        owner = origin.get(frame)
        if owner is None:
            foreign += 1
        elif owner[0] == tap_index:
            problems.append("late or duplicate frame of set %s (%s)" % (owner[1], describe(frame)))
        else:
            problems.append("frame of tap%d set %s delivered on tap%d (%s)" % (
                owner[0], owner[1], tap_index, describe(frame)))
    return problems, foreign


class Worker(threading.Thread):
    def __init__(self, tap, args, sets, owners, origin, lock):
        threading.Thread.__init__(self)
        self.tap, self.args, self.sets, self.owners, self.lock = tap, args, sets, owners, lock
        self.origin = origin
        self.failures, self.results = 0, 0
        self.last = ("-", 0)

    def report(self, line):
        with self.lock:
            log(line)

    def run(self):
        try:
            for loop in range(1, self.args.loops + 1):
                for name, path, expected in self.sets:
                    self.results += 1
                    self.one(loop, name, path, expected)
            self.final_drain()
        except Exception as exc:  # a crashed worker must fail the run, not vanish
            self.failures += 1
            self.report("RESULT tap=%s set=- loop=- status=FAIL reason=worker error: %r" % (self.tap.ifname, exc))

    def check_late(self, frames, when):
        """Judge the frames read after the previous set's verdict; return the foreign count."""
        problems, foreign = classify_late(frames, self.origin, self.tap.index)
        if problems:
            self.failures += 1
            self.report("RESULT tap=%s set=%s loop=%d status=FAIL late_frames=%d foreign=%d when=%s "
                        "reason=frames read after the set was judged: %s" % (
                            self.tap.ifname, self.last[0], self.last[1], len(problems), foreign, when,
                            "; ".join(problems[:5])))
        return foreign

    def final_drain(self):
        """After the last set, wait the grace time and judge every frame still queued."""
        frames = []
        end = time.monotonic() + self.args.grace
        while True:
            left = end - time.monotonic()
            if left <= 0:
                break
            ready, _, _ = select.select([self.tap.fd], [], [], min(left, 0.05))
            if ready:
                frames += self.tap.drain()
        frames += self.tap.drain()
        foreign = self.check_late(frames, "after-last-set")
        self.report("DRAIN tap=%s after_last_set read=%d foreign=%d grace_s=%.1f" % (
            self.tap.ifname, len(frames), foreign, self.args.grace))

    def one(self, loop, name, path, expected):
        tap = self.tap
        stray = tap.drain()
        self.check_late(stray, "before-set-%s" % name)
        self.last = (name, loop)
        before = tap.stats()
        start = time.monotonic()
        received, holder = [], {}
        own = self.owners.get(tap.index, set())

        def send():
            try:
                if self.args.engine == "tcpreplay":
                    holder["r"] = engine_tcpreplay(tap.ifname, path, len(expected), self.args.timeout)
                else:
                    holder["r"] = engine_packet(tap.ifname, expected)
            except Exception as exc:  # name the engine error instead of reporting a timeout
                holder["r"] = (False, "engine error: %r" % exc)

        sender = threading.Thread(target=send)
        sender.start()
        deadline = None
        hard = start + self.args.timeout
        while time.monotonic() < hard:
            if not sender.is_alive() and deadline is None:
                deadline = time.monotonic() + self.args.grace
            if deadline is not None and (time.monotonic() >= deadline or
                                         sum(1 for f in received if f in own) >= len(expected)):
                received += tap.drain()
                break
            ready, _, _ = select.select([tap.fd], [], [], 0.05)
            if ready:
                received += tap.drain()
        sender.join(max(0.0, hard - time.monotonic()) + 1)
        elapsed_ms = int((time.monotonic() - start) * 1000)
        after = tap.stats()
        ok, engine_note = holder.get("r", (False, "engine did not finish within %ds" % self.args.timeout))
        problems, ours, foreign = judge(expected, received, self.owners, tap.index)
        if not ok:
            problems.insert(0, engine_note)
        delta = {key: after[key] - before[key] for key in after}
        want_bytes = sum(len(f) for f in received)
        if delta["tx_packets"] != len(received):
            problems.append("tx_packets +%d but %d frames read" % (delta["tx_packets"], len(received)))
        if delta["tx_bytes"] != want_bytes:
            problems.append("tx_bytes +%d but %d bytes read" % (delta["tx_bytes"], want_bytes))
        for key in ("tx_dropped", "tx_errors"):
            if delta[key]:
                problems.append("%s +%d" % (key, delta[key]))
        status = "FAIL" if problems else "PASS"
        if problems:
            self.failures += 1
        if not problems and 1 < loop < self.args.loops:
            return
        self.report(
            "RESULT tap=%s set=%s loop=%d status=%s engine=%s sent=%d read=%d foreign=%d stray_before=%d "
            "tx_packets=+%d tx_bytes=+%d tx_dropped=+%d tx_errors=+%d elapsed_ms=%d note=%s%s" % (
                tap.ifname, name, loop, status, self.args.engine, len(expected), len(ours), len(foreign),
                len(stray), delta["tx_packets"], delta["tx_bytes"], delta["tx_dropped"], delta["tx_errors"],
                elapsed_ms, engine_note, (" reason=" + "; ".join(problems)) if problems else ""))
        for frame in foreign[:3]:
            self.report("  foreign frame on %s: %s" % (tap.ifname, describe(frame)))


def cmd_replay(args):
    if not os.path.exists("/dev/net/tun"):
        log("ERROR UNSUPPORTED /dev/net/tun is missing")
        return EXIT_UNSUPPORTED
    taps, owners, origin, plan = [], {}, {}, {}
    try:
        for index in range(args.taps):
            sets = []
            for name in SETS_ORDER:
                if args.sets and name not in args.sets:
                    continue
                path = os.path.join(args.pcap_dir, "tap%d-%s.pcap" % (index, name))
                try:
                    sets.append((name, path, read_pcap(path)))
                except (OSError, ValueError) as exc:
                    log("ERROR PCAP unreadable: %s" % exc)
                    return EXIT_FAIL
            if not sets:
                log("ERROR USAGE no frame set selected")
                return EXIT_USAGE
            owners[index] = set(f for _, _, frames in sets for f in frames)
            for set_name, _, frames in sets:
                for frame in frames:
                    origin[frame] = (index, set_name)
            plan[index] = sets
            addr = ""
            if args.addr_prefix:
                addr = "%s.%d.1/24" % (args.addr_prefix, index)
            # "%d" lets the kernel pick the first free interface index.
            tap = Tap(index, args.ifname_prefix + "%d", addr)
            try:
                tap.open()
            except OSError as exc:
                log("ERROR TAP open failed index=%d: %s" % (index, exc))
                if exc.errno in (errno.ENODEV, errno.ENOENT, errno.ENOTSUP):
                    return EXIT_UNSUPPORTED
                return EXIT_FAIL
            taps.append(tap)
            mtu = int(read_text("/sys/class/net/%s/mtu" % tap.ifname) or 0)
            if mtu != args.mtu:
                log("ERROR TAP %s mtu=%d differs from the generated mtu=%d" % (tap.ifname, mtu, args.mtu))
                return EXIT_FAIL
        lock = threading.Lock()
        workers = [Worker(tap, args, plan[tap.index], owners, origin, lock) for tap in taps]
        for worker in workers:
            worker.start()
        for worker in workers:
            worker.join()
        total = sum(w.results for w in workers)
        failed = sum(w.failures for w in workers)
        log("SUMMARY taps=%d loops=%d results=%d failed=%d engine=%s" % (
            len(taps), args.loops, total, failed, args.engine))
        return EXIT_FAIL if failed or total == 0 else EXIT_PASS
    finally:
        names = [tap.ifname for tap in taps]
        for tap in taps:
            tap.close()
        for name in names:
            gone = not os.path.exists("/sys/class/net/%s" % name)
            log("CLEANUP %s removed=%s" % (name, "yes" if gone else "no"))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="cmd")
    gen = sub.add_parser("generate")
    gen.add_argument("--out", required=True)
    gen.add_argument("--taps", type=int, default=1)
    gen.add_argument("--mtu", type=int, default=1500)
    rep = sub.add_parser("replay")
    rep.add_argument("--pcap-dir", required=True)
    rep.add_argument("--engine", choices=("tcpreplay", "packet"), required=True)
    rep.add_argument("--taps", type=int, default=1)
    rep.add_argument("--loops", type=int, default=1)
    rep.add_argument("--ifname-prefix", default="tktap")
    # No address by default: the replay injects and reads frames without one, and an address
    # would add a connected route that can shadow a LAN prefix while the TAPs exist.
    rep.add_argument("--addr-prefix", default="")
    rep.add_argument("--mtu", type=int, default=1500)
    rep.add_argument("--timeout", type=int, default=30)
    rep.add_argument("--grace", type=float, default=2.0)
    rep.add_argument("--sets", type=lambda v: [s for s in v.split(",") if s], default=[])
    args = parser.parse_args()
    if args.cmd == "generate":
        if not 1 <= args.taps <= 16 or not 576 <= args.mtu <= 9000:
            log("ERROR USAGE --taps 1..16 and --mtu 576..9000")
            return EXIT_USAGE
        try:
            return cmd_generate(args)
        except Exception as exc:  # name the cause on the console instead of a bare traceback
            log("ERROR generate: %r" % exc)
            return EXIT_FAIL
    if args.cmd == "replay":
        unknown = [s for s in args.sets if s not in SETS_ORDER]
        if unknown or not 1 <= args.taps <= 16 or not 1 <= args.loops <= 1000 or args.timeout < 1:
            log("ERROR USAGE unknown sets %s or --taps/--loops/--timeout out of range" % unknown)
            return EXIT_USAGE
        try:
            return cmd_replay(args)
        except Exception as exc:  # name the cause on the console instead of a bare traceback
            log("ERROR replay helper: %r" % exc)
            return EXIT_FAIL
    parser.print_help()
    return EXIT_USAGE


if __name__ == "__main__":
    sys.exit(main())
