#!/usr/bin/env python3
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause

"""Allocate, touch and pattern-verify a memory working set.

One run maps --size-mib MiB as private anonymous memory (variant "anon"), as
private anonymous memory advised MADV_HUGEPAGE ("anon-thp"), as a MAP_SHARED
file on a tmpfs mount ("tmpfs-file", --path names the file) or as a memfd
("memfd", the kernel's internal tmpfs). It then:

1. checks that the new mapping reads back as zeros; anon-thp write-touches
   it first, so the check reads huge pages the kernel cleared;
2. write-touches every page and checks that the process RSS counter of the
   mapping type (RssAnon, or RssShmem for tmpfs and memfd), plus the part
   that reclaim moved to swap meanwhile, grew by the size; for anon-thp it
   reports the AnonHugePages growth of /proc/self/smaps_rollup;
3. writes and verifies four patterns of 64-bit little-endian words over the
   whole region, --passes times: walking-ones (word i holds 1 << (i % 64)),
   address-in-address (each word holds its own byte offset in the region),
   random (a seeded random block XOR the chunk offset, so every MiB differs)
   and inverse (the bitwise NOT of the random pattern, so every bit cell
   toggles);
4. for the shared variants, reads the last pattern back through pread() on
   the file descriptor, a path independent of the mapping;
5. for the anonymous variants, forks a child that must see the parent's data;
   the child and then the parent write the inverse into different pages of
   their copy-on-write copies (splitting the huge pages of anon-thp), and
   neither write may show in the other process;
6. unmaps and releases the region and checks that the RSS counter, with its
   swapped part, returned.

The process names itself "memory_pattern" (prctl PR_SET_NAME), so the
kernel log names it, not the interpreter, in a fault the run raised; the
MPC-START line reports the name the kernel holds.

Each line it prints starts with "MPC-": the budget, every phase with its
throughput, the RSS samples with the thresholds, and for a mismatch the
region offset, page, expected word, actual word, their XOR and a re-read
of the same word. Exit status: 0 PASS, 1 data or RSS FAIL, 2 usage or
setup error, 3 size refused by the memory budget, 4 variant not enabled in
this kernel or Python (THP disabled, no memfd_create) or, for anon-thp, data
verified on base pages only because the kernel allocated no huge page, 124
deadline reached.
Only the Python 3 standard library is used.
"""

import argparse
import ctypes
import mmap
import os
import random
import struct
import sys
import time

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import dmabuf_heap_runner as base  # noqa: E402

MIB = 1024 * 1024
CHUNK = MIB
BLOCK = 4096
PATTERNS = ("walking-ones", "address", "random", "inverse")
VARIANT_COUNTER = {"anon": "RssAnon", "anon-thp": "RssAnon", "tmpfs-file": "RssShmem",
                   "memfd": "RssShmem"}
ANON_VARIANTS = ("anon", "anon-thp")
THP_ENABLED = "/sys/kernel/mm/transparent_hugepage/enabled"
MISMATCH_DETAIL_LIMIT = 8
# Pages the fork child, and then the parent, write: one in COW_STRIDE each.
COW_STRIDE = 16
# The task name (comm) of the run, at most 15 bytes, and prctl's PR_SET_NAME.
TASK_NAME = b"memory_pattern"
PR_SET_NAME = 15


class DeadlineReached(Exception):
    """The --deadline-s budget ended before the run completed."""


# emit(text)
# Prints one result line and flushes it, so the lines keep their order with
# a fork child and survive a kill by the caller's timeout.
def emit(text):
    print(text, flush=True)


# set_task_name()
# Names the process TASK_NAME with prctl(PR_SET_NAME) and returns the name the
# kernel holds afterwards, so a fault the run raises is attributed to it.
def set_task_name():
    try:
        libc = ctypes.CDLL(None, use_errno=True)
        libc.prctl(PR_SET_NAME, ctypes.c_char_p(TASK_NAME), 0, 0, 0)
    except (OSError, AttributeError):
        pass
    return read_text("/proc/self/comm") or "unknown"


# proc_kb_fields(path, names)
# Returns {name: kB} for the "Name: value kB" lines of a procfs file.
def proc_kb_fields(path, names):
    values = {}
    try:
        with open(path, encoding="ascii") as handle:
            for line in handle:
                key, _, rest = line.partition(":")
                if key in names:
                    fields = rest.split()
                    if fields and fields[0].isdigit():
                        values[key] = int(fields[0])
    except OSError:
        pass
    return values


# thp_fault_counts()
# Returns the system-wide (thp_fault_alloc, thp_fault_fallback) of
# /proc/vmstat, (-1, -1) when unreadable.
def thp_fault_counts():
    counts = {}
    try:
        with open("/proc/vmstat", encoding="ascii") as handle:
            for line in handle:
                name, _, value = line.partition(" ")
                if name in ("thp_fault_alloc", "thp_fault_fallback"):
                    counts[name] = int(value)
    except (OSError, ValueError):
        pass
    return counts.get("thp_fault_alloc", -1), counts.get("thp_fault_fallback", -1)


# cgroup_memory_high()
# Returns memory.high of the caller's cgroup v2, or "unknown".
def cgroup_memory_high():
    for line in read_text("/proc/self/cgroup").splitlines():
        if line.startswith("0::"):
            value = read_text("/sys/fs/cgroup%s/memory.high" % line[3:].rstrip("/"))
            return value or "unknown"
    return "unknown"


# read_text(path)
# Returns the stripped content of a small sysfs or procfs file, or "".
def read_text(path):
    try:
        with open(path, encoding="ascii") as handle:
            return handle.read().strip()
    except OSError:
        return ""


class PatternSource:
    """Generate one CHUNK of every pattern for a region offset.

    The address and random patterns add or XOR the chunk offset into every
    word through one big-integer operation per chunk. The offset is a multiple
    of CHUNK and every in-chunk word offset is below CHUNK, so the addition
    never carries between words.
    """

    def __init__(self, seed):
        words = CHUNK // 8
        self.ones = int.from_bytes(struct.pack("<Q", 1) * words, "little")
        walk = b"".join(struct.pack("<Q", 1 << bit) for bit in range(64))
        self.walking = walk * (CHUNK // len(walk))
        offsets = b"".join(struct.pack("<Q", word * 8) for word in range(words))
        self.offsets = int.from_bytes(offsets, "little")
        self.random = random.Random(seed).getrandbits(CHUNK * 8)
        self.all_ones = (1 << (CHUNK * 8)) - 1

    def chunk(self, name, offset):
        if name == "walking-ones":
            return self.walking
        if name == "address":
            value = self.offsets + offset * self.ones
        elif name == "random":
            value = self.random ^ (offset * self.ones)
        else:
            value = self.random ^ (offset * self.ones) ^ self.all_ones
        return value.to_bytes(CHUNK, "little")


class Run:
    """State of one variant run: mapping, counters, deadline and findings."""

    def __init__(self, args):
        self.args = args
        self.size = args.size_mib * MIB
        self.page = mmap.PAGESIZE
        self.deadline = time.monotonic() + args.deadline_s
        self.source = PatternSource(args.seed)
        self.counter = VARIANT_COUNTER[args.variant]
        self.fd = -1
        self.map = None
        self.path_created = False
        self.base = None
        self.thp_kb = -1
        self.mismatches = 0
        self.bad_pages = 0
        self.failures = []

    def check_deadline(self, phase):
        if time.monotonic() > self.deadline:
            raise DeadlineReached(phase)

    def sample(self):
        """Returns (counter kB, swapped kB, AnonHugePages kB). Reclaim can move
        pages to swap (zram) between samples: for the anonymous variants the
        swapped pages leave RssAnon for VmSwap, for tmpfs and memfd they leave
        RssShmem for the shmem swap counted in the Swap line of smaps_rollup."""
        status = proc_kb_fields("/proc/self/status", (self.counter, "VmSwap"))
        rollup = proc_kb_fields("/proc/self/smaps_rollup", ("Swap", "AnonHugePages"))
        if self.args.variant in ANON_VARIANTS:
            swapped = status.get("VmSwap", 0)
        else:
            swapped = rollup.get("Swap", 0)
        return status.get(self.counter, -1), swapped, rollup.get("AnonHugePages", -1)

    def open_mapping(self):
        prot = mmap.PROT_READ | mmap.PROT_WRITE
        variant = self.args.variant
        if variant in ANON_VARIANTS:
            self.map = mmap.mmap(-1, self.size, flags=mmap.MAP_PRIVATE | mmap.MAP_ANONYMOUS, prot=prot)
            if variant == "anon-thp":
                self.map.madvise(mmap.MADV_HUGEPAGE)
            return
        if variant == "memfd":
            self.fd = os.memfd_create("testkit-memory-pattern", os.MFD_CLOEXEC)
        else:
            self.fd = os.open(self.args.path, os.O_RDWR | os.O_CREAT | os.O_EXCL | os.O_CLOEXEC, 0o600)
            self.path_created = True
        os.ftruncate(self.fd, self.size)
        self.map = mmap.mmap(self.fd, self.size, flags=mmap.MAP_SHARED, prot=prot)

    def close_mapping(self):
        if self.map is not None:
            self.map.close()
            self.map = None
        if self.fd >= 0:
            os.close(self.fd)
            self.fd = -1
        if self.path_created:
            os.unlink(self.args.path)
            self.path_created = False

    def phase_line(self, phase, pattern, start, passes=1):
        seconds = max(time.monotonic() - start, 1e-6)
        emit("MPC-PHASE variant=%s phase=%s pattern=%s mib=%d seconds=%.3f mib_per_s=%.1f"
             % (self.args.variant, phase, pattern, self.args.size_mib * passes, seconds,
                self.args.size_mib * passes / seconds))

    def report_mismatch(self, pattern, how, offset, expected, actual, reread):
        """Count the bad pages of one chunk and print the first mismatch."""
        first = -1
        bad_pages = 0
        for block in range(0, len(expected), BLOCK):
            if expected[block:block + BLOCK] != actual[block:block + BLOCK]:
                bad_pages += 1
                if first < 0:
                    first = block + base.first_mismatch(expected[block:block + BLOCK],
                                                        actual[block:block + BLOCK])
        self.bad_pages += bad_pages
        self.mismatches += 1
        if self.mismatches > MISMATCH_DETAIL_LIMIT:
            return
        word = first - first % 8
        want = struct.unpack("<Q", expected[word:word + 8])[0]
        got = struct.unpack("<Q", actual[word:word + 8])[0]
        again = struct.unpack("<Q", reread(offset + word))[0]
        emit("MPC-MISMATCH variant=%s pattern=%s via=%s offset=0x%x page=%d expected=0x%016x "
             "actual=0x%016x xor=0x%016x reread=0x%016x bad_pages_in_mib=%d"
             % (self.args.variant, pattern, how, offset + word, (offset + word) // self.page,
                want, got, want ^ got, again, bad_pages))

    def verify_zero(self):
        start = time.monotonic()
        zero = bytes(CHUNK)
        for offset in range(0, self.size, CHUNK):
            self.check_deadline("zero-check")
            data = self.map[offset:offset + CHUNK]
            if data != zero:
                self.report_mismatch("zero", "map", offset, zero, data,
                                     lambda at: self.map[at:at + 8])
        self.phase_line("zero-check", "zero", start)

    def touch(self, value=0xA5):
        # The base is sampled before the zero check: a read fault on tmpfs or
        # memfd already allocates the page, while anon reads map the zero page.
        before, swap_before, huge_before = self.base
        faults_before = thp_fault_counts()
        start = time.monotonic()
        for offset in range(0, self.size, self.page):
            self.map[offset] = value
        self.phase_line("touch", "one-byte-per-page", start)
        after, swap_after, huge_after = self.sample()
        size_kb = self.size // 1024
        need = size_kb * self.args.rss_min_pct // 100
        grown = (after + swap_after) - (before + swap_before)
        ok = before >= 0 and after >= 0 and grown >= need
        emit("MPC-RSS variant=%s step=touched counter=%s before_kb=%d after_kb=%d swap_before_kb=%d "
             "swap_after_kb=%d grown_kb=%d need_kb=%d size_kb=%d status=%s"
             % (self.args.variant, self.counter, before, after, swap_before, swap_after, grown,
                need, size_kb, "ok" if ok else "low"))
        if not ok:
            self.failures.append("%s plus swapped pages grew %d kB after touching %d kB, need %d kB"
                                 % (self.counter, grown, size_kb, need))
        if self.args.variant == "anon-thp":
            # The kernel may fall back to base pages when no huge page can
            # be allocated or compacted: reported, the data checks still run.
            self.thp_kb = -1
            if huge_before >= 0 and huge_after >= 0:
                self.thp_kb = huge_after - huge_before
            faults_after = thp_fault_counts()
            emit("MPC-THP variant=anon-thp anon_huge_kb=%d thp_fault_alloc=+%d thp_fault_fallback=+%d "
                 "enabled=%s defrag=%s status=%s"
                 % (self.thp_kb, faults_after[0] - faults_before[0],
                    faults_after[1] - faults_before[1], read_text(THP_ENABLED) or "absent",
                    read_text("/sys/kernel/mm/transparent_hugepage/defrag") or "absent",
                    "huge" if self.thp_kb > 0 else "base-pages-only"))

    def write_pattern(self, name):
        start = time.monotonic()
        for offset in range(0, self.size, CHUNK):
            self.check_deadline("write-" + name)
            self.map[offset:offset + CHUNK] = self.source.chunk(name, offset)
        if self.fd >= 0:
            self.map.flush()
        self.phase_line("write", name, start)

    def verify_pattern(self, name, how="map"):
        start = time.monotonic()
        before = self.mismatches
        for offset in range(0, self.size, CHUNK):
            self.check_deadline("verify-" + name)
            expected = self.source.chunk(name, offset)
            if how == "map":
                data = self.map[offset:offset + CHUNK]
                reread = lambda at: self.map[at:at + 8]  # noqa: E731
            else:
                data = os.pread(self.fd, CHUNK, offset)
                reread = lambda at: os.pread(self.fd, 8, at)  # noqa: E731
            if data != expected:
                self.report_mismatch(name, how, offset, expected, data, reread)
        self.phase_line("verify-" + how, name, start)
        if self.mismatches != before:
            self.failures.append("pattern %s read back with %d bad MiB through %s"
                                 % (name, self.mismatches - before, how))

    def stride_pages(self, first):
        """Page offsets first, first + COW_STRIDE, ... pages within a chunk."""
        return range(first * self.page, CHUNK, self.page * COW_STRIDE)

    def fork_cow(self):
        """Copy-on-write in both directions after fork. The child verifies the
        parent's random pattern and writes the inverse into page 0 of every
        COW_STRIDE pages of its private copy; the parent then writes the
        inverse into page COW_STRIDE / 2 of every COW_STRIDE pages of its own
        copy. Neither write may reach the other process: the child must still
        read the random pattern in the parent's pages, and the parent in the
        child's."""
        start = time.monotonic()
        child_ready_r, child_ready_w = os.pipe()
        parent_done_r, parent_done_w = os.pipe()
        own, other = self.stride_pages(0), self.stride_pages(COW_STRIDE // 2)
        pid = os.fork()
        if pid == 0:
            status = 0
            try:
                os.close(child_ready_r)
                os.close(parent_done_w)
                for offset in range(0, self.size, CHUNK):
                    if self.map[offset:offset + CHUNK] != self.source.chunk("random", offset):
                        status = 1
                        break
                    inverse = self.source.chunk("inverse", offset)
                    for page in own:
                        self.map[offset + page:offset + page + self.page] = inverse[page:page + self.page]
                    for page in own:
                        if self.map[offset + page:offset + page + self.page] != inverse[page:page + self.page]:
                            status = 2
                    if status:
                        break
                os.write(child_ready_w, b"1")
                os.close(child_ready_w)
                os.read(parent_done_r, 1)
                for offset in range(0, self.size, CHUNK):
                    if status:
                        break
                    expected = self.source.chunk("random", offset)
                    for page in other:
                        if self.map[offset + page:offset + page + self.page] != expected[page:page + self.page]:
                            status = 4
                            break
            except BaseException:  # noqa: B036 - the child must never return to the caller
                status = 3
            os._exit(status)
        os.close(child_ready_w)
        os.close(parent_done_r)
        ready = os.read(child_ready_r, 1)
        os.close(child_ready_r)
        if ready:
            for offset in range(0, self.size, CHUNK):
                inverse = self.source.chunk("inverse", offset)
                for page in other:
                    self.map[offset + page:offset + page + self.page] = inverse[page:page + self.page]
        os.write(parent_done_w, b"1")
        os.close(parent_done_w)
        _, status = os.waitpid(pid, 0)
        code = os.WEXITSTATUS(status) if os.WIFEXITED(status) else 128 + os.WTERMSIG(status)
        emit("MPC-COW variant=%s child_status=%d meaning=%s"
             % (self.args.variant, code,
                {0: "child-saw-parent-data-and-kept-own-copy", 1: "child-saw-wrong-data",
                 2: "child-lost-own-write", 3: "child-error",
                 4: "parent-write-reached-child"}.get(code, "child-killed")))
        if code != 0:
            self.failures.append("fork child status %d (1 wrong inherited data, 2 lost own write, "
                                 "3 error, 4 saw a write of the parent made after fork, above 128 "
                                 "killed by a signal)" % code)
        # The parent's copy: random, with its own inverse pages; the child's
        # inverse pages must not show here.
        before = self.mismatches
        for offset in range(0, self.size, CHUNK):
            expected = bytearray(self.source.chunk("random", offset))
            if ready:
                inverse = self.source.chunk("inverse", offset)
                for page in other:
                    expected[page:page + self.page] = inverse[page:page + self.page]
            expected = bytes(expected)
            data = self.map[offset:offset + CHUNK]
            if data != expected:
                self.report_mismatch("random-after-fork", "map", offset, expected, data,
                                     lambda at: self.map[at:at + 8])
        if self.mismatches != before:
            self.failures.append("the parent's copy changed after fork in %d MiB (a write of the "
                                 "child reached it, or its own write was lost)"
                                 % (self.mismatches - before))
        self.phase_line("fork-cow", "random+inverse", start, passes=3)

    def release(self):
        before, swap_before, _ = self.sample()
        self.close_mapping()
        after, swap_after, _ = self.sample()
        size_kb = self.size // 1024
        allowed = max(self.args.rss_slack_mib * 1024, size_kb * 2 // 100)
        returned = (before + swap_before) - (after + swap_after)
        ok = after >= 0 and returned >= size_kb - allowed
        emit("MPC-RSS variant=%s step=released counter=%s before_kb=%d after_kb=%d swap_before_kb=%d "
             "swap_after_kb=%d returned_kb=%d need_kb=%d status=%s"
             % (self.args.variant, self.counter, before, after, swap_before, swap_after, returned,
                size_kb - allowed, "ok" if ok else "kept"))
        if not ok:
            self.failures.append("%s plus swapped pages returned only %d kB of %d kB after unmap"
                                 % (self.counter, returned, size_kb))


# path_fstype(path)
# Returns the file system type of the mount that holds PATH, from the longest
# matching mount point in /proc/self/mountinfo, or "" when unknown.
def path_fstype(path):
    target = os.path.realpath(path)
    best = ""
    fstype = ""
    try:
        with open("/proc/self/mountinfo", encoding="utf-8", errors="replace") as handle:
            for line in handle:
                left, _, right = line.partition(" - ")
                fields = left.split()
                if len(fields) < 5 or not right:
                    continue
                point = fields[4].encode("ascii", "replace").decode("unicode_escape")
                inside = target == point or target.startswith(point.rstrip("/") + "/")
                if inside and len(point) >= len(best):
                    best = point
                    fstype = right.split()[0]
    except OSError:
        return ""
    return fstype


# budget_refusal(args)
# Returns why the requested size does not fit the memory left now, or "".
def budget_refusal(args):
    info = proc_kb_fields("/proc/meminfo", ("MemAvailable", "CommitLimit", "Committed_AS",
                                            "SwapTotal", "SwapFree"))
    size_kb = args.size_mib * 1024
    overcommit = read_text("/proc/sys/vm/overcommit_memory")
    available = info.get("MemAvailable", -1)
    headroom = -1
    if overcommit == "2" and "CommitLimit" in info and "Committed_AS" in info:
        headroom = info["CommitLimit"] - info["Committed_AS"]
    emit("MPC-BUDGET variant=%s size_kb=%d limit_kb=%d memavailable_kb=%d overcommit=%s "
         "commit_headroom_kb=%d reserve_kb=%d swap_total_kb=%d swap_free_kb=%d swappiness=%s "
         "memory_high=%s"
         % (args.variant, size_kb, args.limit_kb, available, overcommit or "unknown", headroom,
            args.reserve_mib * 1024, info.get("SwapTotal", -1), info.get("SwapFree", -1),
            read_text("/proc/sys/vm/swappiness") or "unknown", cgroup_memory_high()))
    if available < 0:
        return "MemAvailable is not readable"
    need_kb = size_kb
    # Under strict overcommit a private writable mapping is charged at mmap()
    # and a tmpfs or memfd page when it is allocated (shmem_acct_blocks()),
    # so a shared working set over the headroom ends in SIGBUS, not ENOMEM.
    commit_kb = size_kb
    if args.variant in ANON_VARIANTS and not args.no_fork:
        # The copy-on-write pages the child and the parent write after fork;
        # under strict overcommit, dup_mmap() also charges the child's copy
        # of the whole mapping.
        need_kb += 2 * size_kb // COW_STRIDE
        commit_kb += size_kb
    if need_kb + args.reserve_mib * 1024 > available:
        return "%d kB with fork copies plus %d MiB reserve exceeds MemAvailable %d kB" % (
            need_kb, args.reserve_mib, available)
    if args.limit_kb and need_kb > args.limit_kb:
        return "%d kB exceeds the caller's cgroup-bounded limit %d kB" % (need_kb, args.limit_kb)
    if headroom >= 0 and commit_kb > headroom:
        return "overcommit_memory=2 and %d kB exceeds CommitLimit - Committed_AS = %d kB" % (
            commit_kb, headroom)
    return ""


# parse_args(arguments)
# Returns the argparse namespace; exits 2 through argparse on bad input.
def parse_args(arguments):
    parser = argparse.ArgumentParser(description="Allocate, touch and pattern-verify memory")
    parser.add_argument("--variant", required=True, choices=sorted(VARIANT_COUNTER))
    parser.add_argument("--size-mib", required=True, type=int)
    parser.add_argument("--path", default="", help="file to create for --variant tmpfs-file")
    parser.add_argument("--seed", type=int, default=1)
    parser.add_argument("--deadline-s", type=int, default=600)
    parser.add_argument("--limit-kb", type=int, default=0,
                        help="cgroup-bounded available memory from the caller, 0 for none")
    parser.add_argument("--reserve-mib", type=int, default=64,
                        help="MemAvailable that must remain beside the region")
    parser.add_argument("--rss-min-pct", type=int, default=95,
                        help="least RSS growth after touching, in percent of the size")
    parser.add_argument("--rss-slack-mib", type=int, default=16,
                        help="RSS that may stay after unmap (at least 2 percent of the size)")
    parser.add_argument("--no-fork", action="store_true", help="skip the anon fork/CoW step")
    parser.add_argument("--passes", type=int, default=1,
                        help="write and verify passes of the four patterns")
    args = parser.parse_args(arguments)
    if args.size_mib < 1 or args.deadline_s < 1 or not 1 <= args.rss_min_pct <= 100 \
            or not 1 <= args.passes <= 100:
        parser.error("--size-mib and --deadline-s must be >= 1, --rss-min-pct 1..100, "
                     "--passes 1..100")
    if args.variant == "tmpfs-file" and not args.path:
        parser.error("--variant tmpfs-file needs --path")
    return args


# main(arguments)
# Runs one variant and returns the exit status listed in the module docstring.
def main(arguments):
    args = parse_args(arguments)
    comm = set_task_name()
    emit("MPC-START variant=%s size_mib=%d seed=%d deadline_s=%d page=%d chunk=%d path=%s "
         "comm=%s"
         % (args.variant, args.size_mib, args.seed, args.deadline_s, mmap.PAGESIZE, CHUNK,
            args.path or "-", comm.replace(" ", "_")))
    if args.variant == "memfd" and not hasattr(os, "memfd_create"):
        emit("MPC-RESULT variant=memfd status=NA reason=os.memfd_create is not available in "
             "this Python")
        return 4
    if args.variant == "anon-thp":
        enabled = read_text(THP_ENABLED)
        if not enabled or "[never]" in enabled or not hasattr(mmap, "MADV_HUGEPAGE"):
            emit("MPC-RESULT variant=anon-thp status=NA reason=transparent huge pages are not "
                 "available (%s: %s, mmap.MADV_HUGEPAGE %s)"
                 % (THP_ENABLED, enabled or "absent",
                    "present" if hasattr(mmap, "MADV_HUGEPAGE") else "absent"))
            return 4
    if args.variant == "tmpfs-file":
        fstype = path_fstype(os.path.dirname(os.path.abspath(args.path)))
        if fstype != "tmpfs":
            emit("MPC-RESULT variant=tmpfs-file status=ERROR reason=%s is on %s, not tmpfs"
                 % (args.path, fstype or "an unknown file system"))
            return 2
    refusal = budget_refusal(args)
    if refusal:
        emit("MPC-RESULT variant=%s status=SKIP reason=%s" % (args.variant, refusal))
        return 3
    # The run is the first process the OOM killer picks should memory run out.
    try:
        with open("/proc/self/oom_score_adj", "w", encoding="ascii") as handle:
            handle.write("1000\n")
    except OSError:
        pass
    run = Run(args)
    try:
        try:
            run.open_mapping()
        except (OSError, ValueError) as error:
            emit("MPC-RESULT variant=%s status=ERROR reason=map-failed:%s"
                 % (args.variant, error))
            return 2
        emit("MPC-MAP variant=%s counter=%s thp=%s"
             % (args.variant, run.counter,
                read_text("/sys/kernel/mm/transparent_hugepage/enabled") or "absent"))
        run.base = run.sample()
        if args.variant == "anon-thp":
            # A write fault first, so a PMD-aligned range gets a huge page
            # cleared by the kernel; a read first would map the huge zero page,
            # which a later write fault splits into base pages. The zero check
            # then reads the cleared huge pages back.
            run.touch(0)
            run.verify_zero()
        else:
            run.verify_zero()
            run.touch()
        for done in range(args.passes):
            for name in PATTERNS:
                run.write_pattern(name)
                run.verify_pattern(name)
                if name == "random" and done == 0 and args.variant in ANON_VARIANTS \
                        and not args.no_fork:
                    run.fork_cow()
        if run.fd >= 0:
            run.verify_pattern("inverse", how="pread")
        run.release()
    except DeadlineReached as reached:
        emit("MPC-RESULT variant=%s status=TIMEOUT phase=%s deadline_s=%d"
             % (args.variant, reached, args.deadline_s))
        return 124
    except (OSError, MemoryError, ValueError) as error:
        # Not a data verdict: exit 2, never the FAIL status 1.
        emit("MPC-RESULT variant=%s status=ERROR reason=%s: %s"
             % (args.variant, type(error).__name__, error))
        return 2
    finally:
        run.close_mapping()
    if run.failures:
        emit("MPC-RESULT variant=%s status=FAIL bad_mib=%d bad_pages=%d reason=%s"
             % (args.variant, run.mismatches, run.bad_pages, "; ".join(run.failures)))
        return 1
    if args.variant == "anon-thp" and run.thp_kb <= 0:
        # The data checks passed, but on base pages: the huge-page path the
        # variant exists for was not exercised (fragmented or reserved memory).
        emit("MPC-RESULT variant=anon-thp status=NA reason=%s; the data verified on base "
             "pages, the huge-page path was not exercised"
             % ("the kernel allocated no huge page (AnonHugePages +0 kB, see MPC-THP for "
                "thp_fault_fallback)" if run.thp_kb == 0
                else "AnonHugePages is not readable in /proc/self/smaps_rollup"))
        return 4
    emit("MPC-RESULT variant=%s status=PASS size_mib=%d patterns=%s passes=%d%s"
         % (args.variant, args.size_mib, ",".join(PATTERNS), args.passes,
            " anon_huge_kb=%d" % run.thp_kb if args.variant == "anon-thp" else ""))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
