#!/usr/bin/env python3
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
"""File data integrity probes for storage tests.

  write --path P --seed S --size N [--append]
      write N bytes of the seeded pattern to P (truncating it, or appending
      with --append), fsync the file and its directory, and print the
      sha256 of the bytes handed to write()
  hash --path P [--offset O] [--length L] [--direct]
      read P (or L bytes from offset O) and print its sha256, with O_DIRECT
      and a page-aligned buffer when --direct is given
  compare --path P --seed S --size N [--direct]
      read P and compare it with the seeded pattern: print the first
      mismatching offset and the number of mismatching 4 KiB blocks
  evict --path P [--path P2 ...]
      fdatasync each file and drop its clean page cache pages with
      posix_fadvise(POSIX_FADV_DONTNEED), for a caller without root

The pattern is SHAKE-128 of the seed and the 1 MiB chunk index, so each
4 KiB block of a file is distinct and the pattern of N bytes is the prefix of
the pattern of any longer size. Reads report the growth of read_bytes in
/proc/self/io, the bytes this task fetched from the block layer, so a caller
can tell whether a read reached the storage device after the page cache was
dropped.

Every command prints one "<TAG> key=value ..." line on stdout and exits 0 when
it ran, 2 when an operation failed (an "ERROR" line names the operation and
errno) and 3 when the file system does not offer the operation (an
"UNSUPPORTED" line, for example O_DIRECT). Verdicts are the caller's.
"""

import argparse
import errno
import hashlib
import mmap
import os
import sys
import time

PATTERN_CHUNK = 1 << 20
COMPARE_BLOCK = 4096
IO_CHUNK = 1 << 20


def out(tag, **fields):
    print(tag + "".join(" %s=%s" % (k, v) for k, v in fields.items()), flush=True)


def fail(op, exc, path):
    code = getattr(exc, "errno", None)
    name = errno.errorcode.get(code, str(code)) if code is not None else "none"
    out("ERROR", op=op, path=path, errno=name, msg=str(exc).replace(" ", "_"))
    return 2


def pattern(seed, offset, length):
    """Return length bytes of the seeded pattern starting at offset."""
    parts = []
    end = offset + length
    while offset < end:
        index = offset // PATTERN_CHUNK
        start = offset - index * PATTERN_CHUNK
        stop = min(PATTERN_CHUNK, end - index * PATTERN_CHUNK)
        chunk = hashlib.shake_128(b"testkit-storage:%d:%d" % (seed, index)).digest(stop)
        parts.append(chunk[start:stop])
        offset = index * PATTERN_CHUNK + stop
    return b"".join(parts)


def io_read_bytes():
    """Return read_bytes of /proc/self/io, or None without task I/O accounting."""
    try:
        with open("/proc/self/io") as handle:
            for line in handle:
                if line.startswith("read_bytes:"):
                    return int(line.split()[1])
    except (OSError, ValueError):
        return None
    return None


def fsync_dir(path):
    fd = os.open(os.path.dirname(os.path.abspath(path)) or ".", os.O_RDONLY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def cmd_write(args):
    flags = os.O_WRONLY | os.O_CREAT | (os.O_APPEND if args.append else os.O_TRUNC)
    digest = hashlib.sha256()
    begin = time.monotonic()
    try:
        fd = os.open(args.path, flags, 0o600)
        try:
            done = 0
            while done < args.size:
                data = pattern(args.seed, done, min(IO_CHUNK, args.size - done))
                view = memoryview(data)
                while view:
                    view = view[os.write(fd, view):]
                digest.update(data)
                done += len(data)
            os.fsync(fd)
        finally:
            os.close(fd)
        fsync_dir(args.path)
    except OSError as exc:
        return fail("write", exc, args.path)
    seconds = time.monotonic() - begin
    out("WRITE", path=args.path, bytes=args.size, append=int(args.append),
        sha256=digest.hexdigest(), seconds="%.3f" % seconds,
        mibps="%.1f" % (args.size / 1048576.0 / seconds if seconds > 0 else 0.0))
    return 0


def open_for_read(path, direct):
    flags = os.O_RDONLY | (getattr(os, "O_DIRECT", 0) if direct else 0)
    return os.open(path, flags)


def read_range(fd, offset, length, direct, sink):
    """Read length bytes from offset (to EOF when length is None) into sink.

    O_DIRECT reads use an anonymous mmap buffer, which is page aligned, and
    whole buffers at the caller's aligned offsets; the last read may be short
    at end of file. The file offset is set with lseek and the data read with
    readv into that buffer (os.preadv needs Python 3.7). Returns the number
    of bytes read.
    """
    buf = mmap.mmap(-1, IO_CHUNK)
    view = memoryview(buf)
    total = 0
    try:
        os.lseek(fd, offset, os.SEEK_SET)
        while length is None or total < length:
            want = IO_CHUNK if length is None else min(IO_CHUNK, length - total)
            if direct:
                got = os.readv(fd, [view])
                got = min(got, want)
            else:
                got = os.readv(fd, [view[:want]])
            if got <= 0:
                break
            sink(view[:got])
            total += got
            if direct and got < IO_CHUNK:
                break
    finally:
        view.release()
        buf.close()
    return total


def cmd_hash(args):
    if args.direct and not hasattr(os, "O_DIRECT"):
        out("UNSUPPORTED", op="direct", path=args.path, errno="none", msg="no_O_DIRECT_on_this_platform")
        return 3
    if args.direct and args.offset % COMPARE_BLOCK:
        out("ERROR", op="hash", path=args.path, errno="EINVAL", msg="direct_offset_not_4KiB_aligned")
        return 2
    digest = hashlib.sha256()
    before = io_read_bytes()
    begin = time.monotonic()
    try:
        fd = open_for_read(args.path, args.direct)
    except OSError as exc:
        if args.direct and exc.errno == errno.EINVAL:
            out("UNSUPPORTED", op="direct", path=args.path, errno="EINVAL", msg="open_with_O_DIRECT_rejected")
            return 3
        return fail("open", exc, args.path)
    try:
        total = read_range(fd, args.offset, args.length, args.direct, digest.update)
    except OSError as exc:
        if args.direct and exc.errno == errno.EINVAL:
            out("UNSUPPORTED", op="direct", path=args.path, errno="EINVAL", msg="O_DIRECT_read_rejected")
            return 3
        return fail("read", exc, args.path)
    finally:
        os.close(fd)
    seconds = time.monotonic() - begin
    after = io_read_bytes()
    out("HASH", path=args.path, offset=args.offset, bytes=total, direct=int(args.direct),
        sha256=digest.hexdigest(), seconds="%.3f" % seconds,
        io_read_bytes=("NA" if before is None or after is None else after - before))
    return 0


def cmd_compare(args):
    state = {"pos": 0, "bad": 0, "first": None}

    def sink(chunk):
        expect = pattern(args.seed, state["pos"], len(chunk))
        if chunk != expect:
            for block in range(0, len(chunk), COMPARE_BLOCK):
                if chunk[block:block + COMPARE_BLOCK] != expect[block:block + COMPARE_BLOCK]:
                    state["bad"] += 1
                    if state["first"] is None:
                        state["first"] = state["pos"] + block
        state["pos"] += len(chunk)

    try:
        fd = open_for_read(args.path, args.direct)
        try:
            total = read_range(fd, 0, None, args.direct, sink)
        finally:
            os.close(fd)
    except OSError as exc:
        return fail("compare", exc, args.path)
    out("COMPARE", path=args.path, bytes=total, expected_bytes=args.size,
        mismatched_blocks=state["bad"],
        first_mismatch=("none" if state["first"] is None else state["first"]))
    return 0


def cmd_evict(args):
    for path in args.path:
        try:
            fd = os.open(path, os.O_RDONLY)
            try:
                os.fdatasync(fd)
                os.posix_fadvise(fd, 0, 0, os.POSIX_FADV_DONTNEED)
            finally:
                os.close(fd)
        except OSError as exc:
            return fail("evict", exc, path)
        out("EVICT", path=path, advice="POSIX_FADV_DONTNEED")
    return 0


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = parser.add_subparsers(dest="cmd")
    sub.required = True
    p = sub.add_parser("write")
    p.add_argument("--path", required=True)
    p.add_argument("--seed", type=int, required=True)
    p.add_argument("--size", type=int, required=True)
    p.add_argument("--append", action="store_true")
    p = sub.add_parser("hash")
    p.add_argument("--path", required=True)
    p.add_argument("--offset", type=int, default=0)
    p.add_argument("--length", type=int, default=None)
    p.add_argument("--direct", action="store_true")
    p = sub.add_parser("compare")
    p.add_argument("--path", required=True)
    p.add_argument("--seed", type=int, required=True)
    p.add_argument("--size", type=int, required=True)
    p.add_argument("--direct", action="store_true")
    p = sub.add_parser("evict")
    p.add_argument("--path", action="append", required=True)
    args = parser.parse_args()
    if getattr(args, "size", 0) < 0 or getattr(args, "offset", 0) < 0:
        parser.error("--size and --offset must not be negative")
    if not 0 <= getattr(args, "seed", 0) <= 0xFFFFFFFF:
        parser.error("--seed must be 0 to 4294967295")
    handlers = {"write": cmd_write, "hash": cmd_hash, "compare": cmd_compare,
                "evict": cmd_evict}
    return handlers[args.cmd](args)


if __name__ == "__main__":
    sys.exit(main())
