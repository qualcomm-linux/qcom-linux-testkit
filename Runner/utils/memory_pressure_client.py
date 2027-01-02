#!/usr/bin/env python3
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

"""Anonymous memory pressure client with page-content verification.

Fills --mb MiB of anonymous memory, every page with a byte pattern derived
from --id and the page number, then writes <dir>/worker-<id>.ready with the
fill time ("fill_ms=T"). It holds the memory until <dir>/stop exists or
--hold seconds passed, re-verifying every page each --verify-interval
seconds (0 verifies only at the end), and finally verifies every page again.
A periodic pass that sees <dir>/stop appear is abandoned, so only the final
pass runs after the stop request. After each complete pass the slowest pass
so far is written to <dir>/worker-<id>.pass ("max_pass_ms=T"), so the caller
can size its stop deadline from the measured speed. <dir>/worker-<id>.res
gets one line: "ok pages=N passes=P fill_s=F max_pass_s=S" or "corrupt
pages=N passes=P bad=B first_page=F fill_s=F max_pass_s=S". Exit status: 0
when every page read back intact, 1 on corruption, 2 on a usage or
allocation error.
"""

import argparse
import mmap
import os
import sys
import time


# page_patterns(seed, page_size)
# Returns the 256 distinct page contents the client cycles through.
def page_patterns(seed, page_size):
    return [bytes([(seed * 31 + value) & 0xFF]) * page_size for value in range(256)]


# verify_pages(buffer, cycle, page_size, pages, stop=None)
# Returns (bad_pages, first_bad_page) after comparing every full page, or None
# when the file <stop> appeared during the pass. <cycle> is the 256 page
# patterns joined, so 256 pages are compared at a time with one memcmp
# (bytearray slice against bytes); single pages are compared only inside a
# block that differs. A memoryview comparison would compare byte by byte.
def verify_pages(buffer, cycle, page_size, pages, stop=None):
    bad = 0
    first = -1
    block_pages = len(cycle) // page_size
    for block, start in enumerate(range(0, pages, block_pages)):
        if stop and block % 16 == 15 and os.path.exists(stop):
            return None
        count = min(block_pages, pages - start)
        offset = start * page_size
        length = count * page_size
        if buffer[offset:offset + length] == cycle[:length]:
            continue
        for page in range(start, start + count):
            pos = (page - start) * page_size
            if buffer[offset + pos:offset + pos + page_size] != cycle[pos:pos + page_size]:
                bad += 1
                if first < 0:
                    first = page
    return bad, first


def main(arguments):
    parser = argparse.ArgumentParser(description="Hold verifiable anonymous memory")
    parser.add_argument("--id", type=int, required=True)
    parser.add_argument("--mb", type=int, required=True)
    parser.add_argument("--hold", type=int, default=30)
    parser.add_argument("--verify-interval", type=int, default=0)
    parser.add_argument("--dir", required=True)
    args = parser.parse_args(arguments)
    if args.mb < 1 or args.hold < 0 or args.verify_interval < 0:
        print("memory_pressure_client: --mb must be >= 1, --hold and --verify-interval >= 0", file=sys.stderr)
        return 2

    page_size = mmap.PAGESIZE
    pages = args.mb * 1048576 // page_size
    patterns = page_patterns(args.id, page_size)
    cycle = b"".join(patterns)
    result = os.path.join(args.dir, "worker-%d.res" % args.id)
    started = time.monotonic()
    try:
        buffer = bytearray(pages * page_size)
    except MemoryError:
        with open(result, "w", encoding="utf-8") as handle:
            handle.write("alloc-failed mb=%d\n" % args.mb)
        return 2
    for start in range(0, pages, 256):
        offset = start * page_size
        length = min(256, pages - start) * page_size
        buffer[offset:offset + length] = cycle[:length]
    fill_ms = int((time.monotonic() - started) * 1000)
    print("fill: %d pages in %d ms" % (pages, fill_ms), flush=True)
    with open(os.path.join(args.dir, "worker-%d.ready" % args.id), "w", encoding="utf-8") as handle:
        handle.write("fill_ms=%d\n" % fill_ms)

    stop = os.path.join(args.dir, "stop")
    max_pass_ms = 0

    def timed_pass(stop_file):
        nonlocal max_pass_ms
        began = time.monotonic()
        outcome = verify_pages(buffer, cycle, page_size, pages, stop_file)
        took = int((time.monotonic() - began) * 1000)
        if outcome is None:
            print("verify pass abandoned after %d ms: stop requested" % took, flush=True)
            return None
        max_pass_ms = max(max_pass_ms, took)
        print("verify pass: %d ms, %d bad pages" % (took, outcome[0]), flush=True)
        with open(os.path.join(args.dir, "worker-%d.pass" % args.id), "w", encoding="utf-8") as handle:
            handle.write("max_pass_ms=%d\n" % max_pass_ms)
        return outcome

    end = time.monotonic() + args.hold
    next_verify = time.monotonic() + args.verify_interval if args.verify_interval else end + 1
    passes = 0
    bad = 0
    first = -1
    while time.monotonic() < end and not os.path.exists(stop):
        if time.monotonic() >= next_verify:
            outcome = timed_pass(stop)
            if outcome is None:
                break
            bad, first = outcome
            passes += 1
            if bad:
                break
            next_verify = time.monotonic() + args.verify_interval
        time.sleep(0.2)

    if not bad:
        bad, first = timed_pass(None)
        passes += 1
    timing = "fill_s=%.2f max_pass_s=%.2f" % (fill_ms / 1000.0, max_pass_ms / 1000.0)
    with open(result, "w", encoding="utf-8") as handle:
        if bad:
            handle.write("corrupt pages=%d passes=%d bad=%d first_page=%d %s\n" % (pages, passes, bad, first, timing))
        else:
            handle.write("ok pages=%d passes=%d %s\n" % (pages, passes, timing))
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
