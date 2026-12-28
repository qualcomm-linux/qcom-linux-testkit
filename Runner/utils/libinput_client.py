#!/usr/bin/env python3
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
"""Small libinput path-backend client used by the Libinput_* suites.

It loads libinput.so.10 through ctypes, creates a path context, adds every
given event node and prints one parsable line per device. No libinput tool
is needed. Output lines (also the console evidence of the suites):

  ITER <n> created=<0|1> added=<k> failed=<m> create_ms=<f> add_ms=<f> fds=<n>
  DEV <n> <node> sysname=<s> caps=<a,b> ms=<f> name=<quoted>
  FAILDEV <n> <node> errno=<n> ms=<f>
  NEG <n> <node> result=<null|device>
  EVT <n> DEVICE_ADDED <sysname>   (--events: libinput_get_event after dispatch,
                                    the event 'libinput debug-events' prints)
  EVTSUM <n> added=<k> other=<m> dispatch_rc=<r>

Exit status: 0 context created, 3 context could not be created, 4 library
could not be loaded.
"""
import argparse
import ctypes
import os
import sys
import time

CAPS = ("keyboard", "pointer", "touch", "tablet_tool", "tablet_pad",
        "gesture", "switch")

OPEN_CB = ctypes.CFUNCTYPE(ctypes.c_int, ctypes.c_char_p, ctypes.c_int,
                           ctypes.c_void_p)
CLOSE_CB = ctypes.CFUNCTYPE(None, ctypes.c_int, ctypes.c_void_p)


class Interface(ctypes.Structure):
    _fields_ = [("open_restricted", OPEN_CB), ("close_restricted", CLOSE_CB)]


def _open(path, flags, _data):
    try:
        return os.open(path.decode("utf-8", "replace"), flags)
    except OSError as exc:
        return -exc.errno


def _close(fd, _data):
    try:
        os.close(fd)
    except OSError:
        pass


def count_fds():
    try:
        return len(os.listdir("/proc/self/fd"))
    except OSError:
        return -1


def load(path):
    lib = ctypes.CDLL(path, use_errno=True)
    lib.libinput_path_create_context.restype = ctypes.c_void_p
    lib.libinput_path_create_context.argtypes = [ctypes.POINTER(Interface),
                                                 ctypes.c_void_p]
    lib.libinput_path_add_device.restype = ctypes.c_void_p
    lib.libinput_path_add_device.argtypes = [ctypes.c_void_p, ctypes.c_char_p]
    lib.libinput_device_get_sysname.restype = ctypes.c_char_p
    lib.libinput_device_get_sysname.argtypes = [ctypes.c_void_p]
    lib.libinput_device_get_name.restype = ctypes.c_char_p
    lib.libinput_device_get_name.argtypes = [ctypes.c_void_p]
    lib.libinput_device_has_capability.restype = ctypes.c_int
    lib.libinput_device_has_capability.argtypes = [ctypes.c_void_p,
                                                   ctypes.c_int]
    lib.libinput_dispatch.restype = ctypes.c_int
    lib.libinput_dispatch.argtypes = [ctypes.c_void_p]
    lib.libinput_get_event.restype = ctypes.c_void_p
    lib.libinput_get_event.argtypes = [ctypes.c_void_p]
    lib.libinput_event_get_type.restype = ctypes.c_int
    lib.libinput_event_get_type.argtypes = [ctypes.c_void_p]
    lib.libinput_event_get_device.restype = ctypes.c_void_p
    lib.libinput_event_get_device.argtypes = [ctypes.c_void_p]
    lib.libinput_event_destroy.restype = None
    lib.libinput_event_destroy.argtypes = [ctypes.c_void_p]
    lib.libinput_unref.restype = ctypes.c_void_p
    lib.libinput_unref.argtypes = [ctypes.c_void_p]
    return lib


EVENT_DEVICE_ADDED = 1


def drain_events(lib, ctx, idx):
    """Dispatch and print every queued event; DEVICE_ADDED is type 1."""
    rc = lib.libinput_dispatch(ctx)
    added = 0
    other = 0
    while True:
        ev = lib.libinput_get_event(ctx)
        if not ev:
            break
        etype = lib.libinput_event_get_type(ev)
        if etype == EVENT_DEVICE_ADDED:
            dev = lib.libinput_event_get_device(ev)
            sysname = (lib.libinput_device_get_sysname(dev) or b"").decode(
                "utf-8", "replace")
            print("EVT %d DEVICE_ADDED %s" % (idx, sysname))
            added += 1
        else:
            other += 1
        lib.libinput_event_destroy(ev)
    print("EVTSUM %d added=%d other=%d dispatch_rc=%d" % (idx, added, other, rc))


def one_pass(lib, iface, nodes, idx, neg, events=False):
    t0 = time.monotonic()
    ctx = lib.libinput_path_create_context(ctypes.byref(iface), None)
    t1 = time.monotonic()
    if not ctx:
        print("ITER %d created=0 added=0 failed=0 create_ms=%.3f add_ms=0 fds=%d"
              % (idx, (t1 - t0) * 1000.0, count_fds()))
        return False, 0
    added = 0
    failed = 0
    for node in nodes:
        d0 = time.monotonic()
        dev = lib.libinput_path_add_device(ctx, node.encode())
        err = ctypes.get_errno()
        ms = (time.monotonic() - d0) * 1000.0
        if not dev:
            failed += 1
            print("FAILDEV %d %s errno=%d ms=%.3f" % (idx, node, err, ms))
            continue
        added += 1
        sysname = (lib.libinput_device_get_sysname(dev) or b"").decode(
            "utf-8", "replace")
        name = (lib.libinput_device_get_name(dev) or b"").decode(
            "utf-8", "replace")
        caps = [CAPS[c] for c in range(len(CAPS))
                if lib.libinput_device_has_capability(dev, c)]
        print("DEV %d %s sysname=%s caps=%s ms=%.3f name=%r"
              % (idx, node, sysname, ",".join(caps) or "none", ms, name))
    t2 = time.monotonic()
    if events:
        drain_events(lib, ctx, idx)
    if neg:
        bad = lib.libinput_path_add_device(ctx, b"/dev/input/event_none_x")
        print("NEG %d /dev/input/event_none_x result=%s"
              % (idx, "device" if bad else "null"))
    lib.libinput_unref(ctx)
    print("ITER %d created=1 added=%d failed=%d create_ms=%.3f add_ms=%.3f fds=%d"
          % (idx, added, failed, (t1 - t0) * 1000.0, (t2 - t1) * 1000.0,
             count_fds()))
    return True, failed


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--lib", required=True)
    ap.add_argument("--repeat", type=int, default=1)
    ap.add_argument("--negative", action="store_true")
    ap.add_argument("--events", action="store_true")
    ap.add_argument("nodes", nargs="*")
    args = ap.parse_args()
    try:
        lib = load(args.lib)
    except (OSError, AttributeError) as exc:
        print("LOADFAIL %s: %s" % (args.lib, exc))
        return 4
    iface = Interface(OPEN_CB(_open), CLOSE_CB(_close))
    rc = 0
    for idx in range(1, args.repeat + 1):
        ok, _ = one_pass(lib, iface, args.nodes, idx, args.negative,
                          args.events)
        if not ok:
            rc = 3
            break
    sys.stdout.flush()
    return rc


if __name__ == "__main__":
    sys.exit(main())
