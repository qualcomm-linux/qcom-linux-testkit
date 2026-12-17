#!/usr/bin/env python3
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

"""Bounded QRTR control-port service lookup using the public Linux ABI."""

import argparse
import socket
import struct
import sys
import time


AF_QIPCRTR = getattr(socket, "AF_QIPCRTR", 42)
QRTR_PORT_CTRL = 0xFFFFFFFE
QRTR_TYPE_NEW_SERVER = 4
QRTR_TYPE_DEL_SERVER = 5
QRTR_TYPE_NEW_LOOKUP = 10
QRTR_DIAG_SERVICE = 4097
CTRL_PACKET = struct.Struct("<IIIII")


def parse_args():
    parser = argparse.ArgumentParser()
    parser.add_argument("--timeout", type=float, default=2.0)
    # Keep the lookup open after the listing and print later NEW_SERVER and
    # DEL_SERVER notifications, which the name service sends to lookups.
    parser.add_argument("--watch", type=float, default=0.0)
    return parser.parse_args()


def unpack_instance(service, packed_instance):
    if service == QRTR_DIAG_SERVICE:
        return "N/A", packed_instance
    return packed_instance & 0xFF, packed_instance >> 8


def uptime_ms():
    """Return /proc/uptime in milliseconds, or None when it is unreadable."""
    try:
        with open("/proc/uptime", encoding="ascii") as handle:
            return int(float(handle.read().split()[0]) * 1000)
    except (OSError, ValueError, IndexError):
        return None


def watch(sock, seconds):
    """Print server notifications as EVENT lines until <seconds> elapse."""
    start = time.monotonic()
    begin = uptime_ms()
    print("WATCH begin seconds={}{}".format(
        seconds, "" if begin is None else " uptime_ms={}".format(begin)), flush=True)
    while True:
        remaining = seconds - (time.monotonic() - start)
        if remaining <= 0:
            break
        sock.settimeout(remaining)
        try:
            payload = sock.recv(CTRL_PACKET.size)
        except socket.timeout:
            break
        except OSError as error:
            print("QRTR watch receive failed: {}".format(error), file=sys.stderr)
            return 1
        if len(payload) != CTRL_PACKET.size:
            continue
        command, service, packed_instance, node, port = CTRL_PACKET.unpack(payload)
        if command not in (QRTR_TYPE_NEW_SERVER, QRTR_TYPE_DEL_SERVER):
            continue
        version, instance = unpack_instance(service, packed_instance)
        print("EVENT {} {} {} {} {} {} {}".format(
            int((time.monotonic() - start) * 1000),
            "new" if command == QRTR_TYPE_NEW_SERVER else "del",
            service, version, instance, node, port), flush=True)
    print("WATCH end", flush=True)
    return 0


def main():
    args = parse_args()
    if args.timeout <= 0:
        print("timeout must be positive", file=sys.stderr)
        return 2
    if args.watch < 0:
        print("watch must not be negative", file=sys.stderr)
        return 2

    try:
        sock = socket.socket(AF_QIPCRTR, socket.SOCK_DGRAM, 0)
    except OSError as error:
        print("AF_QIPCRTR socket failed: {}".format(error), file=sys.stderr)
        return 1

    with sock:
        sock.settimeout(args.timeout)
        try:
            local_node, _ = sock.getsockname()
            request = CTRL_PACKET.pack(QRTR_TYPE_NEW_LOOKUP, 0, 0, 0, 0)
            sock.sendto(request, (local_node, QRTR_PORT_CTRL))
        except (OSError, ValueError) as error:
            print("QRTR lookup request failed: {}".format(error), file=sys.stderr)
            return 1

        print("Service Version Instance Node Port")
        while True:
            try:
                payload = sock.recv(CTRL_PACKET.size)
            except socket.timeout:
                print("QRTR lookup response timed out", file=sys.stderr)
                return 1
            except OSError as error:
                print("QRTR lookup receive failed: {}".format(error), file=sys.stderr)
                return 1

            if len(payload) != CTRL_PACKET.size:
                continue
            command, service, packed_instance, node, port = CTRL_PACKET.unpack(payload)
            if command != QRTR_TYPE_NEW_SERVER:
                continue
            if service == 0 and packed_instance == 0 and node == 0 and port == 0:
                if args.watch > 0:
                    sys.stdout.flush()
                    return watch(sock, args.watch)
                return 0

            version, instance = unpack_instance(service, packed_instance)
            print("{} {} {} {} {}".format(service, version, instance, node, port))


if __name__ == "__main__":
    sys.exit(main())
