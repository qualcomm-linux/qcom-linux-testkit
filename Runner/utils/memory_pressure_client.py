#!/usr/bin/env python3
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

"""Anonymous memory pressure client with page-content verification.

Fills --mb MiB of anonymous memory, every page with a byte pattern derived
from --id and the page number, then writes <dir>/worker-<id>.ready. It holds
the memory until <dir>/stop exists or --hold seconds passed, re-verifying
every page each --verify-interval seconds (0 verifies only at the end), and
finally verifies every page again. <dir>/worker-<id>.res gets one line:
"ok pages=N passes=P" or "corrupt pages=N passes=P bad=B first_page=F".
Exit status: 0 when every page read back intact, 1 on corruption, 2 on a
usage or allocation error.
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


# verify_pages(buffer, patterns, page_size, pages)
# Returns (bad_pages, first_bad_page) after comparing every full page.
def verify_pages(buffer, patterns, page_size, pages):
    view = memoryview(buffer)
    bad = 0
    first = -1
    for page in range(pages):
        offset = page * page_size
        if view[offset:offset + page_size] != patterns[page & 0xFF]:
            bad += 1
            if first < 0:
                first = page
    view.release()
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
    result = os.path.join(args.dir, "worker-%d.res" % args.id)
    try:
        buffer = bytearray(pages * page_size)
    except MemoryError:
        with open(result, "w", encoding="utf-8") as handle:
            handle.write("alloc-failed mb=%d\n" % args.mb)
        return 2
    for page in range(pages):
        offset = page * page_size
        buffer[offset:offset + page_size] = patterns[page & 0xFF]
    open(os.path.join(args.dir, "worker-%d.ready" % args.id), "w", encoding="utf-8").close()

    stop = os.path.join(args.dir, "stop")
    end = time.monotonic() + args.hold
    next_verify = time.monotonic() + args.verify_interval if args.verify_interval else end + 1
    passes = 0
    bad = 0
    first = -1
    while time.monotonic() < end and not os.path.exists(stop):
        if time.monotonic() >= next_verify:
            bad, first = verify_pages(buffer, patterns, page_size, pages)
            passes += 1
            if bad:
                break
            next_verify = time.monotonic() + args.verify_interval
        time.sleep(0.2)

    if not bad:
        bad, first = verify_pages(buffer, patterns, page_size, pages)
        passes += 1
    with open(result, "w", encoding="utf-8") as handle:
        if bad:
            handle.write("corrupt pages=%d passes=%d bad=%d first_page=%d\n" % (pages, passes, bad, first))
        else:
            handle.write("ok pages=%d passes=%d\n" % (pages, passes))
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
