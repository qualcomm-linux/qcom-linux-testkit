#!/usr/bin/env python3
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
"""Request and release pads of a running GStreamer element.

  gst_dynamic_pads.py --pipeline DESC --element NAME --template TEMPLATE
                      --branch DESC [--branch DESC ...] [--cycles N]
                      [--warmup SEC] [--hold SEC] [--state-timeout SEC]

DESC of --pipeline is a gst-launch-1.0 description holding the element NAME,
for example a camera source with one stream already linked. The pipeline is
set to PLAYING and runs --warmup seconds. Then every cycle requests one pad
from TEMPLATE per --branch while PLAYING, links it to a new bin built from
that branch description, holds --hold seconds, and releases the pads again in
reverse order (unlink, branch to NULL, deactivate, release), then holds
--hold seconds with only the pipeline's own streams. In every branch "{id}"
is replaced by c<cycle>s<branch>, so identity elements get unique names.

The caps reaching every identity and its last-message are printed like
"gst-launch-1.0 -v" does, so the stream checks written for gst-launch logs
apply unchanged. Every pad operation prints a line
  DYNPAD t=<seconds> action=<request|link|release|state> id=<id> pad=<pad> ok=<0|1> [error=...]
and the run ends with
  DYNPAD-SUMMARY requested=<n> released=<n> failed=<n> errors=<n>
After the cycles the pipeline gets EOS and must drain within
--state-timeout seconds ("Got EOS from element" is printed as gst-launch
does).

Exit status: 0 when every pad operation succeeded and the bus carried no
error, 1 when one failed or the bus carried an error, 2 when the pipeline
could not be built or started.
"""

import argparse
import sys
import time

try:
    import gi
    gi.require_version('Gst', '1.0')
    from gi.repository import Gst
except (ImportError, ValueError) as exc:
    print('DYNPAD-SUMMARY requested=0 released=0 failed=0 errors=1 python-gi=missing (%s)' % exc, flush=True)
    sys.exit(2)

T0 = time.monotonic()
ERRORS = []
COUNTS = {'requested': 0, 'released': 0, 'failed': 0}


def now():
    return time.monotonic() - T0


def log(action, ident, pad, ok, error=None):
    line = 'DYNPAD t=%.3f action=%s id=%s pad=%s ok=%d' % (now(), action, ident, pad, 1 if ok else 0)
    if error:
        line += ' error=%s' % str(error).replace('\n', ' ')
        COUNTS['failed'] += 1
    print(line, flush=True)


def deep_notify(_obj, orig, pspec):
    """Print identity last-message changes in the gst-launch-1.0 -v format."""
    if pspec.name != 'last-message':
        return
    value = orig.get_property(pspec.name)
    if value is not None:
        print('%s: last-message = %s' % (orig.get_path_string(), value), flush=True)


def caps_probe(pad, info):
    """Print the caps reaching an identity sink pad in the gst-launch-1.0 -v
    format. A pad probe sees every caps event, where notify::caps of pads
    inside a bin added at run time is not delivered reliably."""
    event = info.get_event()
    if event is not None and event.type == Gst.EventType.CAPS:
        print('%s: caps = %s' % (pad.get_path_string(), event.parse_caps().to_string()), flush=True)
    return Gst.PadProbeReturn.OK


def watch_identities(bin_):
    """Install the caps probe on the sink pad of every identity in <bin_>."""
    it = bin_.iterate_recurse()
    while True:
        ret, element = it.next()
        if ret == Gst.IteratorResult.RESYNC:
            it.resync()
            continue
        if ret != Gst.IteratorResult.OK:
            break
        factory = element.get_factory()
        if factory is not None and factory.get_name() == 'identity':
            element.get_static_pad('sink').add_probe(Gst.PadProbeType.EVENT_DOWNSTREAM, caps_probe)


def pump(bus, seconds):
    """Dispatch bus messages for <seconds>, recording errors; True on EOS."""
    end = time.monotonic() + seconds
    while True:
        left = end - time.monotonic()
        if left <= 0:
            return False
        msg = bus.timed_pop(int(min(left, 0.2) * Gst.SECOND))
        if msg is None:
            continue
        if msg.type == Gst.MessageType.ERROR:
            err, dbg = msg.parse_error()
            text = 'ERROR: from element %s: %s' % (msg.src.get_path_string(), err.message)
            print(text, flush=True)
            if dbg:
                print('Additional debug info:\n%s' % dbg, flush=True)
            ERRORS.append(text)
        elif msg.type == Gst.MessageType.WARNING:
            warn, _dbg = msg.parse_warning()
            print('WARNING: from element %s: %s' % (msg.src.get_path_string(), warn.message), flush=True)
        elif msg.type == Gst.MessageType.EOS:
            print('Got EOS from element "%s".' % msg.src.get_name(), flush=True)
            return True


def request(pipeline, element, template, desc, ident):
    templ = element.get_pad_template(template)
    if templ is None:
        log('request', ident, '-', False, 'element %s has no pad template %s' % (element.get_name(), template))
        return None
    try:
        branch = Gst.parse_bin_from_description(desc.replace('{id}', ident), True)
    except Exception as exc:  # GLib.Error from the parser
        log('link', ident, '-', False, 'branch does not parse: %s' % exc)
        return None
    branch.set_name('branch_%s' % ident)
    watch_identities(branch)
    pipeline.add(branch)
    branch.sync_state_with_parent()
    pad = element.request_pad(templ, None, None)
    if pad is None:
        pipeline.remove(branch)
        branch.set_state(Gst.State.NULL)
        log('request', ident, '-', False, 'request_pad returned no pad')
        return None
    COUNTS['requested'] += 1
    log('request', ident, pad.get_name(), True)
    ret = pad.link(branch.get_static_pad('sink'))
    if ret != Gst.PadLinkReturn.OK:
        log('link', ident, pad.get_name(), False, 'pad link returned %s' % ret.value_nick)
        return (pad, branch)
    log('link', ident, pad.get_name(), True)
    return (pad, branch)


def release(pipeline, element, entry, ident, state_timeout):
    pad, branch = entry
    name = pad.get_name()
    sink = branch.get_static_pad('sink')
    if pad.is_linked():
        pad.unlink(sink)
    if branch.set_state(Gst.State.NULL) == Gst.StateChangeReturn.FAILURE:
        log('state', ident, name, False, 'branch did not reach NULL')
    branch.get_state(int(state_timeout * Gst.SECOND))
    pipeline.remove(branch)
    pad.set_active(False)
    element.release_request_pad(pad)
    if element.get_static_pad(name) is not None:
        log('release', ident, name, False, 'pad %s is still on %s after release' % (name, element.get_name()))
        return
    COUNTS['released'] += 1
    log('release', ident, name, True)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('--pipeline', required=True)
    ap.add_argument('--element', required=True)
    ap.add_argument('--template', required=True)
    ap.add_argument('--branch', action='append', required=True)
    ap.add_argument('--cycles', type=int, default=1)
    ap.add_argument('--warmup', type=float, default=3.0)
    ap.add_argument('--hold', type=float, default=5.0)
    ap.add_argument('--state-timeout', type=float, default=10.0)
    args = ap.parse_args()

    Gst.init(None)
    try:
        pipeline = Gst.parse_launch(args.pipeline)
    except Exception as exc:  # GLib.Error from the parser
        print('ERROR: pipeline does not parse: %s' % exc, flush=True)
        print('DYNPAD-SUMMARY requested=0 released=0 failed=0 errors=1', flush=True)
        return 2
    pipeline.connect('deep-notify', deep_notify)
    watch_identities(pipeline)
    element = pipeline.get_by_name(args.element)
    if element is None:
        print('ERROR: no element named %s in the pipeline' % args.element, flush=True)
        print('DYNPAD-SUMMARY requested=0 released=0 failed=0 errors=1', flush=True)
        return 2
    bus = pipeline.get_bus()
    print('Setting pipeline to PLAYING ...', flush=True)
    pipeline.set_state(Gst.State.PLAYING)
    ret, state, _pending = pipeline.get_state(int(args.state_timeout * Gst.SECOND))
    pump(bus, 0)
    if ret == Gst.StateChangeReturn.FAILURE or state != Gst.State.PLAYING:
        print('ERROR: pipeline did not reach PLAYING within %gs (%s, state %s)' % (
            args.state_timeout, ret.value_nick, state.value_nick), flush=True)
        pipeline.set_state(Gst.State.NULL)
        print('DYNPAD-SUMMARY requested=0 released=0 failed=0 errors=%d' % (len(ERRORS) + 1), flush=True)
        return 2
    log('state', 'pipeline', '-', True)
    pump(bus, args.warmup)

    for cycle in range(1, args.cycles + 1):
        live = []
        for index, desc in enumerate(args.branch):
            ident = 'c%ds%d' % (cycle, index)
            entry = request(pipeline, element, args.template, desc, ident)
            if entry is not None:
                live.append((ident, entry))
            pump(bus, 0.2)
        pump(bus, args.hold)
        for ident, entry in reversed(live):
            release(pipeline, element, entry, ident, args.state_timeout)
            pump(bus, 0.2)
        _r, state, _p = pipeline.get_state(0)
        if state != Gst.State.PLAYING:
            log('state', 'cycle%d' % cycle, '-', False, 'pipeline left PLAYING (%s)' % state.value_nick)
        pump(bus, args.hold)

    pipeline.send_event(Gst.Event.new_eos())
    drained = pump(bus, args.state_timeout)
    if not drained:
        ERRORS.append('ERROR: no EOS within %gs' % args.state_timeout)
        print(ERRORS[-1], flush=True)
    pipeline.set_state(Gst.State.NULL)
    print('DYNPAD-SUMMARY requested=%d released=%d failed=%d errors=%d' % (
        COUNTS['requested'], COUNTS['released'], COUNTS['failed'], len(ERRORS)), flush=True)
    return 0 if COUNTS['failed'] == 0 and not ERRORS else 1


if __name__ == '__main__':
    try:
        sys.exit(main())
    except Exception as exc:  # report instead of a bare traceback
        print('ERROR: client failed: %s: %s' % (type(exc).__name__, exc), flush=True)
        print('DYNPAD-SUMMARY requested=%d released=%d failed=%d errors=%d' % (
            COUNTS['requested'], COUNTS['released'], COUNTS['failed'], len(ERRORS) + 1), flush=True)
        sys.exit(1)
