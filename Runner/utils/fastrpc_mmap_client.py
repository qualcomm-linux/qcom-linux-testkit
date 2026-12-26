#!/usr/bin/env python3
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
"""FastRPC memory-map client for the FastRPC_Memory_Map_* suites.

Drives the public FastRPC user API of the image (libcdsprpc.so, from
quic/fastrpc) through ctypes: rpcmem_alloc() DMA buffers are mapped into the
DSP user process with fastrpc_mmap(FASTRPC_MAP_FD) and released with
fastrpc_munmap(). The DSP reads every mapped buffer back through the image's
calculator example: calculator_sum() on the mapped buffer must return the sum
the CPU computed, which proves that the DSP saw the data the CPU wrote through
the SMMU mapping. The hap_example skeleton, when present, additionally makes
the DSP look the mapping up with HAP_mmap_get() on the mapped fd.

Every mode writes a tab-separated report (--report):
    status  PASS|FAIL|SKIP
    reason  <one line>
    case.<name>  <PASS|FAIL|SKIP> <detail>
    kpi.<name>   <detail>
and prints one line per check on stdout. Exit status: 0 PASS, 1 FAIL,
2 SKIP, 3 usage or setup error.

Return codes are AEE codes from inc/AEEStdErr.h; DSP-side codes carry the
0x80000400 offset. The expectations of the negative cases come from
src/fastrpc_mem.c: fd < 0, offset != 0, reserved or out-of-range flags give
AEE_EBADPARM, a second map of the same fd AEE_EALREADY, an unmap without a
map AEE_ENOSUCHMAP and a kernel MEM_MAP refusal AEE_EFAILED.
"""

import argparse
import ctypes
import errno
import fcntl
import os
import random
import signal
import struct
import sys
import threading
import time

AEE_SUCCESS = 0
AEE_EFAILED = 0x01
AEE_ENOMEMORY = 0x02
AEE_EBADPARM = 0x0E
AEE_EUNSUPPORTED = 0x14
AEE_EALREADY = 0x1A
AEE_ENOSUCHMAP = 0x48
DSP_AEE_EOFFSET = 0x80000400

RPCMEM_HEAP_ID_SYSTEM = 25
RPCMEM_DEFAULT_FLAGS = 1
FASTRPC_MAP_RESERVED = 1
FASTRPC_MAP_FD = 2
FASTRPC_MAP_MAX = 19
DSPRPC_CONTROL_UNSIGNED_MODULE = 2

CALC_URI = ("file:///libcalculator_skel.so?calculator_skel_handle_invoke"
            "&_modver=1.0&_idlver=1.2.3")
HAP_URI = ("file:///libhap_example_skel.so?hap_example_skel_handle_invoke"
           "&_modver=1.0")

# DMA_BUF_IOCTL_SYNC = _IOW('b', 0, struct dma_buf_sync { __u64 flags; })
DMA_BUF_IOCTL_SYNC = 0x40086200
DMA_BUF_SYNC_WRITE = 2
DMA_BUF_SYNC_START = 0
DMA_BUF_SYNC_END = 4

PAGE = os.sysconf("SC_PAGE_SIZE") if hasattr(os, "sysconf") else 4096
ELEM = 4  # calculator_sum takes int32 elements
PERIOD = 1009  # prime pattern period, not a divisor of any page count
LINE = 64  # cache-line granule of the mismatch localizer
MISMATCH_PAGES = 256  # pages summed after a wrong read (generic bound)
MISMATCH_LINE_PAGES = 2  # wrong pages split into 64-byte lines


def aee(rc):
    """Readable AEE code."""
    names = {AEE_SUCCESS: "AEE_SUCCESS", AEE_EFAILED: "AEE_EFAILED",
             AEE_ENOMEMORY: "AEE_ENOMEMORY", AEE_EBADPARM: "AEE_EBADPARM",
             AEE_EUNSUPPORTED: "AEE_EUNSUPPORTED",
             AEE_EALREADY: "AEE_EALREADY", AEE_ENOSUCHMAP: "AEE_ENOSUCHMAP"}
    rc &= 0xFFFFFFFF
    base = rc - DSP_AEE_EOFFSET if rc >= DSP_AEE_EOFFSET else rc
    name = names.get(base, "unknown")
    if rc >= DSP_AEE_EOFFSET:
        name = "DSP " + name
    return "0x%x(%s)" % (rc, name)


def base_code(rc):
    rc &= 0xFFFFFFFF
    return rc - DSP_AEE_EOFFSET if rc >= DSP_AEE_EOFFSET else rc


class Report:
    """Collects per-case results; writes the TSV report."""

    def __init__(self, path, prefix):
        self.path = path
        self.prefix = prefix
        self.rows = []
        self.counts = {"PASS": 0, "FAIL": 0, "SKIP": 0}
        self.first = {}
        self.lock = threading.Lock()

    def case(self, name, status, detail):
        with self.lock:
            self.rows.append(("case.%s" % name, "%s %s" % (status, detail)))
            self.counts[status] += 1
            self.first.setdefault(status, "%s: %s" % (name, detail))
        print("[%s] %s %s: %s" % (status, self.prefix, name, detail),
              flush=True)

    def kpi(self, name, detail):
        with self.lock:
            self.rows.append(("kpi.%s" % name, detail))
        print("[KPI] %s %s: %s" % (self.prefix, name, detail), flush=True)

    def finish(self, status=None, reason=None):
        if status is None:
            if self.counts["FAIL"]:
                status = "FAIL"
            elif self.counts["PASS"]:
                status = "PASS"
            else:
                status = "SKIP"
        if reason is None:
            reason = self.first.get(status, "passed=%d failed=%d skipped=%d" % (
                self.counts["PASS"], self.counts["FAIL"], self.counts["SKIP"]))
            if status == "PASS":
                reason = "passed=%d failed=0 skipped=%d" % (
                    self.counts["PASS"], self.counts["SKIP"])
        reason = reason.replace("\t", " ").replace("\n", " ")
        with open(self.path, "w") as rep:
            rep.write("key\tvalue\nstatus\t%s\nreason\t%s\n" % (status, reason))
            for key, val in self.rows:
                rep.write("%s\t%s\n" % (key, val.replace("\t", " ")))
        print("[RESULT] %s %s: %s" % (self.prefix, status, reason), flush=True)
        return {"PASS": 0, "FAIL": 1, "SKIP": 2}[status]


class Api:
    """ctypes binding of the FastRPC user API and the example stubs."""

    def __init__(self, rpc_lib, calc_lib, hap_lib):
        mode = getattr(ctypes, "RTLD_GLOBAL", 0)
        self.rpc = ctypes.CDLL(rpc_lib, mode=mode)
        self.calc = ctypes.CDLL(calc_lib, mode=mode)
        self.hap = ctypes.CDLL(hap_lib, mode=mode) if hap_lib else None
        r = self.rpc
        r.rpcmem_alloc.restype = ctypes.c_void_p
        r.rpcmem_alloc.argtypes = [ctypes.c_int, ctypes.c_uint32, ctypes.c_int]
        r.rpcmem_free.restype = None
        r.rpcmem_free.argtypes = [ctypes.c_void_p]
        r.rpcmem_to_fd.restype = ctypes.c_int
        r.rpcmem_to_fd.argtypes = [ctypes.c_void_p]
        r.fastrpc_mmap.restype = ctypes.c_int
        r.fastrpc_mmap.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_void_p,
                                   ctypes.c_int, ctypes.c_size_t, ctypes.c_int]
        r.fastrpc_munmap.restype = ctypes.c_int
        r.fastrpc_munmap.argtypes = [ctypes.c_int, ctypes.c_int,
                                     ctypes.c_void_p, ctypes.c_size_t]
        r.remote_session_control.restype = ctypes.c_int
        r.remote_session_control.argtypes = [ctypes.c_uint32, ctypes.c_void_p,
                                             ctypes.c_uint32]
        c = self.calc
        c.calculator_open.restype = ctypes.c_int
        c.calculator_open.argtypes = [ctypes.c_char_p,
                                      ctypes.POINTER(ctypes.c_uint64)]
        c.calculator_close.restype = ctypes.c_int
        c.calculator_close.argtypes = [ctypes.c_uint64]
        c.calculator_sum.restype = ctypes.c_int
        c.calculator_sum.argtypes = [ctypes.c_uint64, ctypes.c_void_p,
                                     ctypes.c_int,
                                     ctypes.POINTER(ctypes.c_int64)]
        if self.hap is not None:
            h = self.hap
            h.hap_example_open.restype = ctypes.c_int
            h.hap_example_open.argtypes = [ctypes.c_char_p,
                                           ctypes.POINTER(ctypes.c_uint64)]
            h.hap_example_close.restype = ctypes.c_int
            h.hap_example_close.argtypes = [ctypes.c_uint64]
            h.hap_example_mem_fastrpc_mmap.restype = ctypes.c_int
            h.hap_example_mem_fastrpc_mmap.argtypes = [ctypes.c_uint64,
                                                       ctypes.c_int,
                                                       ctypes.c_int]


class Buf:
    """One rpcmem DMA buffer."""

    def __init__(self, api, size):
        self.api = api
        self.size = size
        self.ptr = api.rpc.rpcmem_alloc(RPCMEM_HEAP_ID_SYSTEM,
                                        RPCMEM_DEFAULT_FLAGS, size)
        self.fd = api.rpc.rpcmem_to_fd(self.ptr) if self.ptr else -1
        self.mapped = False
        self.expected = None

    def ok(self):
        return bool(self.ptr) and self.fd >= 0

    def fill(self, seed, sync=False):
        """Write a seeded int32 pattern, return its sum.

        The pattern (idx * mul + seed) % PERIOD repeats every PERIOD
        elements, so one period is built and tiled with memmove.
        """
        count = self.size // ELEM
        mul = 7 + (seed % 13)
        period = [(idx * mul + seed) % PERIOD for idx in range(PERIOD)]
        reps, rest = divmod(count, PERIOD)
        data = struct.pack("<%di" % PERIOD, *period) * reps + \
            struct.pack("<%di" % rest, *period[:rest])
        if sync:
            dma_sync(self.fd, DMA_BUF_SYNC_START | DMA_BUF_SYNC_WRITE)
        ctypes.memmove(self.ptr, data, len(data))
        if sync:
            dma_sync(self.fd, DMA_BUF_SYNC_END | DMA_BUF_SYNC_WRITE)
        self.expected = sum(period) * reps + sum(period[:rest])
        return self.expected

    def fill_tail(self, seed, sync=False):
        """Rewrite only the last page, update the expected sum."""
        count = self.size // ELEM
        start = max(0, count - PAGE // ELEM)
        arr = (ctypes.c_int32 * count).from_address(self.ptr)
        if sync:
            dma_sync(self.fd, DMA_BUF_SYNC_START | DMA_BUF_SYNC_WRITE)
        delta = 0
        for idx in range(start, count):
            val = (idx * 3 + seed * 11) % 997
            delta += val - arr[idx]
            arr[idx] = val
        if sync:
            dma_sync(self.fd, DMA_BUF_SYNC_END | DMA_BUF_SYNC_WRITE)
        self.expected += delta
        return self.expected

    def free(self):
        if self.ptr:
            self.api.rpc.rpcmem_free(self.ptr)
        self.ptr = None
        self.fd = -1


def dma_sync(fd, flags):
    fcntl.ioctl(fd, DMA_BUF_IOCTL_SYNC, struct.pack("Q", flags))


class Session:
    """DSP user process on one domain, reached through the calculator."""

    def __init__(self, api, domain, uri_suffix, unsigned):
        self.api = api
        self.domain = domain
        self.suffix = "&_dom=%s" % uri_suffix
        self.unsigned = unsigned
        self.handle = ctypes.c_uint64(0)
        self.hap_handle = None

    def open(self):
        if self.unsigned:
            ctrl = struct.pack("ii", self.domain, 1)
            buf = ctypes.create_string_buffer(ctrl, len(ctrl))
            rc = self.api.rpc.remote_session_control(
                DSPRPC_CONTROL_UNSIGNED_MODULE, buf, len(ctrl))
            if rc:
                return "remote_session_control(DSPRPC_CONTROL_UNSIGNED_MODULE)" \
                       " returned %s" % aee(rc)
        rc = self.api.calc.calculator_open(
            (CALC_URI + self.suffix).encode(), ctypes.byref(self.handle))
        if rc:
            return "calculator_open(%s) returned %s" % (CALC_URI + self.suffix,
                                                        aee(rc))
        return None

    def close(self):
        if self.hap_handle is not None:
            self.api.hap.hap_example_close(self.hap_handle)
            self.hap_handle = None
        if self.handle.value:
            self.api.calc.calculator_close(self.handle)
            self.handle = ctypes.c_uint64(0)

    def mmap(self, buf, fd=None, offset=0, length=None, flags=FASTRPC_MAP_FD):
        return self.api.rpc.fastrpc_mmap(
            self.domain, buf.fd if fd is None else fd, buf.ptr, offset,
            buf.size if length is None else length, flags)

    def munmap(self, buf, fd=None):
        return self.api.rpc.fastrpc_munmap(
            self.domain, buf.fd if fd is None else fd, buf.ptr, buf.size)

    def dsp_sum(self, buf, offset=0, length=None):
        """calculator_sum over [offset, offset + length) of the buffer."""
        length = buf.size - offset if length is None else length
        res = ctypes.c_int64(0)
        rc = self.api.calc.calculator_sum(self.handle, buf.ptr + offset,
                                          length // ELEM, ctypes.byref(res))
        return rc, res.value

    def localize_mismatch(self, buf):
        """Print where the DSP view of a buffer differs from the CPU view.

        One reread of the whole buffer, then the DSP and CPU sums of each
        page (at most MISMATCH_PAGES pages), then of each 64-byte line of
        the first MISMATCH_LINE_PAGES wrong pages, with the CPU values of
        each wrong line. Returns a one-line summary for the reason.
        """
        rc, again = self.dsp_sum(buf)
        reread = ("reread %s" % aee(rc)) if rc else (
            "reread %s" % ("matches" if again == buf.expected else
                           "DSP sum %d" % again))
        print("[MISMATCH] %d bytes at fd %d: %s" % (buf.size, buf.fd, reread),
              flush=True)
        pages, lines = [], []
        npages = (buf.size + PAGE - 1) // PAGE
        for page in range(min(npages, MISMATCH_PAGES)):
            off = page * PAGE
            length = min(PAGE, buf.size - off)
            rc, dsp = self.dsp_sum(buf, off, length)
            cpu = sum(struct.unpack("<%di" % (length // ELEM),
                                    ctypes.string_at(buf.ptr + off, length)))
            if rc or dsp != cpu:
                pages.append(page)
                print("[MISMATCH] page %d (bytes %d-%d): DSP %s, CPU sum %d"
                      % (page, off, off + length - 1,
                         aee(rc) if rc else "sum %d" % dsp, cpu), flush=True)
        if npages > MISMATCH_PAGES:
            print("[MISMATCH] page scan bounded to the first %d of %d pages"
                  % (MISMATCH_PAGES, npages), flush=True)
        for page in pages[:MISMATCH_LINE_PAGES]:
            base = page * PAGE
            for off in range(base, min(base + PAGE, buf.size), LINE):
                vals = struct.unpack("<%di" % (LINE // ELEM),
                                     ctypes.string_at(buf.ptr + off, LINE))
                rc, dsp = self.dsp_sum(buf, off, LINE)
                if rc or dsp != sum(vals):
                    lines.append(off)
                    print("[MISMATCH] line at byte %d: DSP %s, CPU sum %d, "
                          "CPU words %s" % (off, aee(rc) if rc else
                                            "sum %d" % dsp, sum(vals),
                                            " ".join(str(v) for v in vals)),
                          flush=True)
        return "%s; %d wrong page(s), %d wrong 64-byte line(s)%s" % (
            reread, len(pages), len(lines),
            ", first at byte %d" % lines[0] if lines else "")

    def verify(self, buf):
        """None when the DSP read back the expected sum, else the reason."""
        rc, got = self.dsp_sum(buf)
        if rc:
            return "calculator_sum on %d bytes returned %s" % (buf.size, aee(rc))
        if got != buf.expected:
            where = self.localize_mismatch(buf)
            return "DSP sum %d != CPU sum %d over %d bytes (stale or wrong " \
                   "data through the mapping; %s)" % (got, buf.expected,
                                                      buf.size, where)
        return None

    def hap_open(self):
        if self.api.hap is None:
            return "hap_example stub library not supplied"
        handle = ctypes.c_uint64(0)
        rc = self.api.hap.hap_example_open((HAP_URI + self.suffix).encode(),
                                           ctypes.byref(handle))
        if rc:
            return "hap_example_open returned %s" % aee(rc)
        self.hap_handle = handle
        return None


def map_verify_unmap(sess, size, seed, rep=None, name=None):
    """Alloc, fill, map, DSP-verify, unmap, free. Returns None or reason."""
    buf = Buf(sess.api, size)
    if not buf.ok():
        return "rpcmem_alloc(%d) failed" % size
    try:
        buf.fill(seed)
        rc = sess.mmap(buf)
        if rc:
            return "fastrpc_mmap(fd=%d, %d bytes) returned %s" % (buf.fd, size,
                                                                aee(rc))
        buf.mapped = True
        why = sess.verify(buf)
        rc = sess.munmap(buf)
        buf.mapped = False
        if why:
            return why
        if rc:
            return "fastrpc_munmap(fd=%d) returned %s" % (buf.fd, aee(rc))
        if rep is not None:
            rep.case(name, "PASS", "%d bytes mapped, DSP sum %d matches, "
                     "unmapped" % (size, buf.expected))
        return None
    finally:
        if buf.mapped:
            sess.munmap(buf)
        buf.free()


def expect_rc(rep, name, got, want, what):
    if base_code(got) in want:
        rep.case(name, "PASS", "%s returned %s as expected" % (what, aee(got)))
        return True
    rep.case(name, "FAIL", "%s returned %s, expected %s" % (
        what, aee(got), " or ".join(aee(w) for w in want)))
    return False


def probe_support(sess, rep):
    """Map one page. Returns True when fastrpc_mmap is usable."""
    buf = Buf(sess.api, PAGE)
    if not buf.ok():
        rep.case("probe", "FAIL", "rpcmem_alloc(%d) failed, the DMA heap "
                 "/dev/dma_heap/system or the FastRPC allocator is unusable"
                 % PAGE)
        return False
    try:
        rc = sess.mmap(buf)
        if base_code(rc) == AEE_EUNSUPPORTED:
            rep.case("probe", "SKIP", "fastrpc_mmap returned %s: the kernel "
                     "has no FASTRPC_IOCTL_MEM_MAP (ENOTTY) or the DSP image "
                     "does not support it" % aee(rc))
            return False
        if rc:
            rep.case("probe", "FAIL", "fastrpc_mmap of one page returned %s"
                     % aee(rc))
            return False
        sess.munmap(buf)
        return True
    finally:
        buf.free()


# --- modes -------------------------------------------------------------------
def mode_api(sess, args, rep):
    """Map lifecycle per size, DSP access, remap and the API error paths."""
    for size in args.sizes:
        why = map_verify_unmap(sess, size, size // PAGE, rep,
                               "map_dsp_read_unmap_%dk" % (size // 1024))
        if why:
            rep.case("map_dsp_read_unmap_%dk" % (size // 1024), "FAIL", why)

    buf = Buf(sess.api, 64 * 1024)
    if not buf.ok():
        rep.case("remap", "FAIL", "rpcmem_alloc(65536) failed")
        return
    try:
        buf.fill(3)
        rc1 = sess.mmap(buf)
        rc2 = sess.mmap(buf)
        expect_rc(rep, "neg_double_map", rc2, (AEE_EALREADY,),
                  "second fastrpc_mmap of a mapped fd")
        why = sess.verify(buf) if rc1 == 0 else "first map returned %s" % aee(rc1)
        rc3 = sess.munmap(buf)
        rc4 = sess.munmap(buf)
        expect_rc(rep, "neg_double_unmap", rc4, (AEE_ENOSUCHMAP,),
                  "second fastrpc_munmap of the fd")
        rc5 = sess.mmap(buf)
        buf.fill(5)
        why2 = sess.verify(buf) if rc5 == 0 else "remap returned %s" % aee(rc5)
        rc6 = sess.munmap(buf)
        if rc1 or rc3 or rc5 or rc6 or why or why2:
            rep.case("remap", "FAIL", "map %s, DSP read: %s, unmap %s, remap "
                     "%s, DSP read after remap: %s, unmap %s" % (
                         aee(rc1), why or "ok", aee(rc3), aee(rc5),
                         why2 or "ok", aee(rc6)))
        else:
            rep.case("remap", "PASS", "map, DSP read, unmap, remap of the "
                     "same fd with new data, DSP read and unmap succeeded")

        expect_rc(rep, "neg_unmap_never_mapped", sess.munmap(buf),
                  (AEE_ENOSUCHMAP,), "fastrpc_munmap of an unmapped fd")
        expect_rc(rep, "neg_bad_fd", sess.mmap(buf, fd=-1), (AEE_EBADPARM,),
                  "fastrpc_mmap(fd=-1)")
        expect_rc(rep, "neg_nonzero_offset", sess.mmap(buf, offset=PAGE),
                  (AEE_EBADPARM,), "fastrpc_mmap(offset=%d)" % PAGE)
        expect_rc(rep, "neg_reserved_flag",
                  sess.mmap(buf, flags=FASTRPC_MAP_RESERVED), (AEE_EBADPARM,),
                  "fastrpc_mmap(flags=FASTRPC_MAP_RESERVED)")
        expect_rc(rep, "neg_flag_out_of_range",
                  sess.mmap(buf, flags=FASTRPC_MAP_MAX), (AEE_EBADPARM,),
                  "fastrpc_mmap(flags=FASTRPC_MAP_MAX)")

        # A file descriptor that is not a DMA buffer reaches the kernel
        # FASTRPC_IOCTL_MEM_MAP, which must refuse it without harm.
        rfd, wfd = os.pipe()
        try:
            rc = sess.mmap(buf, fd=rfd)
            if rc == 0:
                sess.munmap(buf, fd=rfd)
            expect_rc(rep, "neg_non_dmabuf_fd", rc, (AEE_EFAILED,),
                      "fastrpc_mmap of a pipe fd")
        finally:
            os.close(rfd)
            os.close(wfd)
        why = map_verify_unmap(sess, 4 * PAGE, 11)
        if why:
            rep.case("session_after_errors", "FAIL", why)
        else:
            rep.case("session_after_errors", "PASS", "map, DSP read and unmap "
                     "still succeed after the refused requests")
    finally:
        buf.free()

    if args.hap:
        why = sess.hap_open()
        if why:
            rep.case("dsp_hap_mmap_get", "FAIL", why)
            return
        hbuf = Buf(sess.api, PAGE)
        try:
            rc = sess.mmap(hbuf) if hbuf.ok() else -1
            if rc:
                rep.case("dsp_hap_mmap_get", "FAIL", "fastrpc_mmap returned %s"
                         % aee(rc))
                return
            rc = sess.api.hap.hap_example_mem_fastrpc_mmap(
                sess.hap_handle, hbuf.fd, hbuf.size)
            urc = sess.munmap(hbuf)
            if rc or urc:
                rep.case("dsp_hap_mmap_get", "FAIL", "DSP HAP_mmap_get of the "
                         "mapped fd returned %s, unmap %s" % (aee(rc), aee(urc)))
            else:
                rep.case("dsp_hap_mmap_get", "PASS", "the DSP found the "
                         "fastrpc_mmap mapping of fd %d with HAP_mmap_get"
                         % hbuf.fd)
        finally:
            hbuf.free()


def mode_coherency(sess, args, rep):
    """One mapping, many CPU rewrites, the DSP must read each new pattern."""
    for sync in (False, True):
        name = "rewrite_%s" % ("dmabuf_sync" if sync else "no_cpu_sync")
        buf = Buf(sess.api, args.size)
        if not buf.ok():
            rep.case(name, "FAIL", "rpcmem_alloc(%d) failed" % args.size)
            continue
        try:
            buf.fill(1, sync)
            rc = sess.mmap(buf)
            if rc:
                rep.case(name, "FAIL", "fastrpc_mmap returned %s" % aee(rc))
                continue
            bad = []
            for rnd in range(args.rounds):
                if rnd % 2:
                    buf.fill_tail(rnd, sync)
                else:
                    buf.fill(rnd + 2, sync)
                why = sess.verify(buf)
                if why:
                    bad.append("round %d (%s): %s" % (
                        rnd, "last page" if rnd % 2 else "full", why))
            rc = sess.munmap(buf)
            if rc:
                bad.append("fastrpc_munmap returned %s" % aee(rc))
            if bad:
                rep.case(name, "FAIL", "%d of %d rounds wrong, first: %s" % (
                    len(bad), args.rounds, bad[0]))
            else:
                rep.case(name, "PASS", "%d rewrites (full and last page) of "
                         "one %d byte mapping read back by the DSP%s" % (
                             args.rounds, args.size,
                             " with DMA_BUF_IOCTL_SYNC" if sync else
                             " without CPU cache maintenance"))
        except OSError as exc:
            rep.case(name, "FAIL", "DMA_BUF_IOCTL_SYNC failed: %s" % exc)
        finally:
            buf.free()


def mode_fragmented(sess, args, rep):
    """Many live mappings of mixed sizes from a fragmented allocation."""
    rnd = random.Random(args.seed)
    live = []
    failures = []
    try:
        for _ in range(args.buffers):
            pages = rnd.choice((1, 1, 2, 3, 5, 8, 13, 17, 31, 64, 129, 257))
            live.append(Buf(sess.api, pages * PAGE))
        # Free every third buffer and allocate different sizes into the holes.
        for idx in range(0, len(live), 3):
            live[idx].free()
            live[idx] = Buf(sess.api, rnd.choice((2, 7, 33, 96)) * PAGE)
        if not all(b.ok() for b in live):
            rep.case("allocate", "FAIL", "%d of %d rpcmem_alloc calls failed" %
                     (sum(1 for b in live if not b.ok()), len(live)))
            return
        total = sum(b.size for b in live)
        for idx, buf in enumerate(live):
            buf.fill(1000 + idx)
            rc = sess.mmap(buf)
            if rc:
                failures.append("map #%d (%d bytes) returned %s" % (
                    idx, buf.size, aee(rc)))
            else:
                buf.mapped = True
        if failures:
            rep.case("map_all", "FAIL", "%d of %d maps failed, first: %s" % (
                len(failures), len(live), failures[0]))
        else:
            rep.case("map_all", "PASS", "%d buffers, %d bytes, mapped at once"
                     % (len(live), total))
        bad = [why for why in (sess.verify(b) for b in live if b.mapped) if why]
        if bad:
            rep.case("dsp_read_all", "FAIL", "%d buffers read wrong, first: %s"
                     % (len(bad), bad[0]))
        else:
            rep.case("dsp_read_all", "PASS", "the DSP read back every live "
                     "mapping with the expected sum")
        order = [b for b in live if b.mapped]
        rnd.shuffle(order)
        bad = []
        for pos, buf in enumerate(order):
            rc = sess.munmap(buf)
            buf.mapped = False
            if rc:
                bad.append("unmap returned %s" % aee(rc))
                continue
            # Survivors must stay intact while their neighbours go.
            if pos % 8 == 0:
                for other in order[pos + 1:pos + 3]:
                    why = sess.verify(other)
                    if why:
                        bad.append("after unmapping a neighbour: %s" % why)
        if bad:
            rep.case("unmap_shuffled", "FAIL", "%d problems, first: %s" % (
                len(bad), bad[0]))
        else:
            rep.case("unmap_shuffled", "PASS", "%d mappings unmapped in random "
                     "order, survivors still read back correctly" % len(order))
    finally:
        for buf in live:
            if buf.mapped:
                sess.munmap(buf)
            buf.free()
    why = map_verify_unmap(sess, args.final_size, 77)
    if why:
        rep.case("map_after_release", "FAIL", why)
    else:
        rep.case("map_after_release", "PASS", "a %d byte mapping works after "
                 "the fragmented set was released" % args.final_size)


def mem_available_kb():
    try:
        with open("/proc/meminfo") as mem:
            for line in mem:
                if line.startswith("MemAvailable:"):
                    return int(line.split()[1])
    except (OSError, ValueError):
        pass
    return 0


def mode_exhaustion(sess, args, rep):
    """Map chunks until refused or capped, then release all and recover."""
    avail_mb = mem_available_kb() // 1024
    cap_mb = args.max_mb
    if args.mem_percent and avail_mb:
        cap_mb = min(cap_mb, avail_mb * args.mem_percent // 100)
    chunk = args.chunk_kb * 1024
    print("[INFO] chunk=%d bytes cap=%d MiB (MemAvailable=%d MiB, max %d%%)"
          % (chunk, cap_mb, avail_mb, args.mem_percent), flush=True)
    held = []
    refusal = None
    stop = "cap"
    try:
        while (len(held) + 1) * chunk <= cap_mb * 1024 * 1024:
            buf = Buf(sess.api, chunk)
            if not buf.ok():
                buf.free()
                stop = "alloc"
                break
            if len(held) < 2:
                buf.fill(len(held))
            rc = sess.mmap(buf)
            if rc:
                refusal = rc
                buf.free()
                stop = "map"
                break
            buf.mapped = True
            held.append(buf)
        mapped_mb = len(held) * chunk // (1024 * 1024)
        rep.kpi("mapped_before_stop", "chunks=%d mapped_mib=%d stop=%s%s" % (
            len(held), mapped_mb, stop,
            " refusal=%s" % aee(refusal) if refusal is not None else ""))
        if stop == "map":
            expect_rc(rep, "clean_refusal", refusal,
                      (AEE_ENOMEMORY, AEE_EFAILED),
                      "fastrpc_mmap after %d MiB mapped" % mapped_mb)
            # A DSP read at the limit needs room for the invoke's own
            # mapping, so its result is a KPI. The verdict reads the first
            # mappings back after the two newest chunks are released.
            if held:
                why = sess.verify(held[0])
                rep.kpi("read_at_limit", why or "the first mapping read back "
                        "with no headroom left")
            for buf in held[2:][-2:]:
                rc = sess.munmap(buf)
                if rc:
                    rep.case("headroom_release", "FAIL", "unmapping one of "
                             "the newest chunks after the refusal failed: %s"
                             % aee(rc))
                    continue
                buf.mapped = False
                held.remove(buf)
                buf.free()
        elif stop == "alloc":
            rep.case("clean_refusal", "SKIP", "rpcmem_alloc ran out after %d "
                     "MiB before fastrpc_mmap refused a mapping, the DMA heap "
                     "limit was reached first" % mapped_mb)
        else:
            rep.kpi("limit_reached", "no, the %d MiB cap was reached with %d "
                    "chunks mapped and no refusal, raise --max-mb or "
                    "--mem-percent to reach the mapping limit"
                    % (cap_mb, len(held)))
        if held:
            bad = [why for why in (sess.verify(b) for b in held[:2]) if why]
            if bad:
                rep.case("mappings_intact", "FAIL", bad[0])
            else:
                rep.case("mappings_intact", "PASS", "the first mappings "
                         "still read back correctly with %d chunks (%d MiB) "
                         "mapped" % (len(held),
                                     len(held) * chunk // (1024 * 1024)))
        bad = []
        for buf in held:
            rc = sess.munmap(buf)
            buf.mapped = False
            if rc:
                bad.append(aee(rc))
        if bad:
            rep.case("release_all", "FAIL", "%d of %d unmaps failed, first %s"
                     % (len(bad), len(held), bad[0]))
        else:
            rep.case("release_all", "PASS", "%d mappings released" % len(held))
    finally:
        for buf in held:
            if buf.mapped:
                sess.munmap(buf)
            buf.free()
    for attempt in range(2):
        why = map_verify_unmap(sess, chunk, 99 + attempt)
        if why:
            rep.case("recovery_%d" % attempt, "FAIL", why)
        else:
            rep.case("recovery_%d" % attempt, "PASS", "a %d byte mapping and "
                     "DSP read succeed after the release" % chunk)


def worker_loop(sess, rounds, wid, tid, sizes, out):
    rnd = random.Random(wid * 1000 + tid)
    errors = []
    for rno in range(rounds):
        size = rnd.choice(sizes)
        why = map_verify_unmap(sess, size, wid * 100000 + tid * 1000 + rno)
        if why:
            errors.append((rno, why))
    out.append((tid, errors))


def error_summary(out, limit=4):
    """Every distinct error of a worker: count, threads and rounds."""
    groups = {}
    for tid, lst in out:
        for rno, why in lst:
            grp = groups.setdefault(why, {"n": 0, "tids": set(), "rounds": []})
            grp["n"] += 1
            grp["tids"].add(tid)
            grp["rounds"].append(rno)
    total = sum(g["n"] for g in groups.values())
    order = sorted(groups.items(), key=lambda kv: min(kv[1]["rounds"]))
    parts = ["%dx %s (thread %s, rounds %d-%d)" % (
        g["n"], why, ",".join(str(t) for t in sorted(g["tids"])),
        min(g["rounds"]), max(g["rounds"])) for why, g in order[:limit]]
    if len(order) > limit:
        parts.append("and %d more distinct error(s)" % (len(order) - limit))
    return total, len(order), "; ".join(parts)


def concurrency_child(args, wid, wfd):
    if args.deadline:
        # The default SIGALRM action ends a stuck worker, so no orphan keeps
        # its DSP session after the suite timeout killed the parent.
        signal.signal(signal.SIGALRM, signal.SIG_DFL)
        signal.alarm(args.deadline)
    t0 = time.monotonic()
    status = "ok"
    detail = ""
    try:
        api = Api(args.rpc_lib, args.calc_lib, None)
        sess = Session(api, args.domain, args.uri_suffix, args.unsigned)
        why = sess.open()
        if why:
            status, detail = "fail", why
        else:
            out = []
            threads = [threading.Thread(target=worker_loop, args=(
                sess, args.rounds, wid, tid, args.sizes, out))
                for tid in range(args.threads)]
            for thr in threads:
                thr.start()
            for thr in threads:
                thr.join()
            nerr, ndistinct, summary = error_summary(out)
            if len(out) != args.threads:
                status, detail = "fail", "%d of %d threads ended abnormally" % (
                    args.threads - len(out), args.threads)
            elif nerr:
                status, detail = "fail", "%d errors, %d distinct: %s" % (
                    nerr, ndistinct, summary)
            sess.close()
    except Exception as exc:  # pylint: disable=broad-except
        status, detail = "fail", "exception %r" % exc
    t1 = time.monotonic()
    os.write(wfd, ("%d %s %.6f %.6f %s\n" % (wid, status, t0, t1, detail)
                   ).encode())
    os.close(wfd)
    os._exit(0)


def probe_child(args):
    """Probe fastrpc_mmap support in a child, so the parent stays unloaded.

    Returns None when usable, else (status, reason)."""
    rfd, wfd = os.pipe()
    pid = os.fork()
    if pid == 0:
        os.close(rfd)
        msg = "PASS ok"
        try:
            api = Api(args.rpc_lib, args.calc_lib, None)
            sess = Session(api, args.domain, args.uri_suffix, args.unsigned)
            why = sess.open()
            if why:
                msg = "FAIL cannot open a DSP session: %s" % why
            else:
                prep = Report(os.devnull, args.label or "probe")
                if not probe_support(sess, prep):
                    msg = "%s %s" % (prep.rows[-1][1].split(" ", 1)[0],
                                     prep.rows[-1][1].split(" ", 1)[1])
                sess.close()
        except Exception as exc:  # pylint: disable=broad-except
            msg = "FAIL probe exception %r" % exc
        os.write(wfd, msg.encode())
        os.close(wfd)
        os._exit(0)
    os.close(wfd)
    with os.fdopen(rfd) as rd:
        line = rd.read().strip()
    os.waitpid(pid, 0)
    if line.startswith("PASS"):
        return None
    if not line:
        return ("FAIL", "the probe process died before reporting")
    status, _, reason = line.partition(" ")
    return (status, reason)


def hold_child(args, res_w, rel_r):
    """Open one DSP session, report it on res_w, hold it until rel_r ends."""
    if args.deadline:
        signal.signal(signal.SIGALRM, signal.SIG_DFL)
        signal.alarm(args.deadline)
    msg = "ok"
    sess = None
    try:
        api = Api(args.rpc_lib, args.calc_lib, None)
        sess = Session(api, args.domain, args.uri_suffix, args.unsigned)
        why = sess.open()
        if why:
            msg = "refused " + why
    except Exception as exc:  # pylint: disable=broad-except
        msg = "refused exception %r" % exc
    os.write(res_w, (msg + "\n").encode())
    os.close(res_w)
    if msg == "ok":
        os.read(rel_r, 1)
        sess.close()
    os._exit(0)


def hold_open(args, inherited):
    """Fork a session holder. Returns (pid, release fd, message)."""
    res_r, res_w = os.pipe()
    rel_r, rel_w = os.pipe()
    pid = os.fork()
    if pid == 0:
        os.close(res_r)
        os.close(rel_w)
        # Earlier holders end on EOF of their release pipe, so no later
        # holder may keep a copy of its write end.
        for fd in inherited:
            os.close(fd)
        hold_child(args, res_w, rel_r)
    os.close(res_w)
    os.close(rel_r)
    with os.fdopen(res_r) as rd:
        msg = rd.read().strip()
    return pid, rel_w, msg or "refused the holder died before reporting"


def release_holders(holders):
    for _, rel_w in holders:
        os.close(rel_w)
    for pid, _ in holders:
        os.waitpid(pid, 0)


def mode_capacity(args, rep):
    """Concurrent DSP sessions this domain and PD accept right now.

    Sessions are opened and held one at a time, each in its own process, up
    to --workers, until an open is refused. Two rounds must agree, and an open
    after each release must succeed. The refused open at the limit is the
    measurement, not a failure. Returns (status, reason), or None on FAIL."""
    bound = args.workers
    counts = []
    stops = []
    for rnd in (1, 2):
        holders = []
        stop = "no refusal up to the bound %d" % bound
        try:
            while len(holders) < bound:
                pid, rel_w, msg = hold_open(args, [w for _, w in holders])
                if msg != "ok":
                    os.close(rel_w)
                    os.waitpid(pid, 0)
                    stop = "open %d %s" % (len(holders) + 1,
                                           msg.partition(" ")[2])
                    break
                holders.append((pid, rel_w))
        finally:
            release_holders(holders)
        counts.append(len(holders))
        stops.append(stop)
        print("[CAPACITY] %s round %d: held %d, %s" % (
            rep.prefix, rnd, len(holders), stop), flush=True)
        if not holders:
            continue
        pid, rel_w, msg = hold_open(args, [])
        os.close(rel_w)
        os.waitpid(pid, 0)
        if msg != "ok":
            rep.case("reopen_%d" % rnd, "FAIL", "open after releasing %d held "
                     "session(s) %s" % (len(holders), msg.partition(" ")[2]))
    cap = min(counts)
    rep.kpi("capacity", "%d" % cap)
    rep.kpi("capacity_note", "held %d, %s" % (cap, stops[counts.index(cap)]))
    if counts[0] != counts[1]:
        rep.case("stable", "FAIL", "capacity differs between rounds: held %d "
                 "(%s), then %d (%s)" % (counts[0], stops[0], counts[1],
                                         stops[1]))
    if cap == 0:
        rep.case("first_open", "FAIL", "no session could be held: %s"
                 % stops[0])
    if rep.counts["FAIL"]:
        return None
    return ("PASS", "capacity %d (%s)" % (cap, stops[0]))


def mode_concurrency(args, rep):
    """Workers with their own DSP sessions, threads sharing each session."""
    probe = probe_child(args)
    if probe is not None:
        rep.case("probe", probe[0], probe[1])
        return
    results = []
    pids = []
    for wid in range(args.workers):
        rfd, wfd = os.pipe()
        pid = os.fork()
        if pid == 0:
            os.close(rfd)
            concurrency_child(args, wid, wfd)
        os.close(wfd)
        pids.append((wid, pid, rfd))
    for wid, pid, rfd in pids:
        with os.fdopen(rfd) as rd:
            line = rd.read().strip()
        _, wst = os.waitpid(pid, 0)
        if not line:
            results.append((wid, "fail", 0.0, 0.0, "worker died, wait status "
                            "0x%x" % wst))
            continue
        fld = line.split(" ", 4)
        results.append((int(fld[0]), fld[1], float(fld[2]), float(fld[3]),
                        fld[4] if len(fld) > 4 else ""))
    ops = args.rounds * args.threads
    for wid, st, t0, t1, detail in results:
        if st == "ok":
            rep.case("worker_%d" % wid, "PASS", "%d map, DSP read and unmap "
                     "cycles on %d threads in %.2fs" % (ops, args.threads,
                                                       t1 - t0))
        else:
            rep.case("worker_%d" % wid, "FAIL", detail)
    good = [r for r in results if r[1] == "ok"]
    if len(good) >= 2:
        latest_start = max(r[2] for r in good)
        earliest_end = min(r[3] for r in good)
        if latest_start < earliest_end:
            rep.case("overlap", "PASS", "all %d workers ran together for %.2fs"
                     % (len(good), earliest_end - latest_start))
        else:
            rep.case("overlap", "SKIP", "the workers did not overlap (latest "
                     "start %.2fs after the first end), raise --rounds"
                     % (latest_start - earliest_end))


def fd_count():
    try:
        return len(os.listdir("/proc/self/fd"))
    except OSError:
        return -1


def rss_kb():
    try:
        with open("/proc/self/status") as st:
            for line in st:
                if line.startswith("VmRSS:"):
                    return int(line.split()[1])
    except (OSError, ValueError):
        pass
    return -1


def mode_stability(sess, args, rep):
    """Repeated map cycles with session reopen; resource drift is gated."""
    sizes = args.sizes
    start = time.monotonic()
    done = 0
    errors = []
    base_fd = base_rss = None
    samples = []
    while done < args.iterations:
        if args.duration and time.monotonic() - start >= args.duration:
            break
        why = map_verify_unmap(sess, sizes[done % len(sizes)], done)
        if why:
            errors.append("iteration %d: %s" % (done, why))
            if len(errors) >= 5:
                break
        done += 1
        if args.reopen_every and done % args.reopen_every == 0:
            sess.close()
            why = sess.open()
            if why:
                errors.append("reopen after iteration %d: %s" % (done, why))
                break
        if done == args.warmup:
            base_fd, base_rss = fd_count(), rss_kb()
        if done % 25 == 0:
            samples.append((done, fd_count(), rss_kb()))
            print("[STAB] iteration=%d fds=%d rss_kb=%d" % samples[-1],
                  flush=True)
    end_fd, end_rss = fd_count(), rss_kb()
    rep.kpi("iterations", "done=%d requested=%d elapsed_s=%.1f" % (
        done, args.iterations, time.monotonic() - start))
    if errors:
        rep.case("cycles", "FAIL", "%d failed cycles, first: %s" % (
            len(errors), errors[0]))
    elif done == 0:
        rep.case("cycles", "FAIL", "no cycle completed")
    else:
        rep.case("cycles", "PASS", "%d map, DSP read and unmap cycles, session "
                 "reopened every %d" % (done, args.reopen_every))
    if base_fd is None:
        rep.case("fd_drift", "SKIP", "fewer than --warmup %d cycles ran, no "
                 "baseline" % args.warmup)
        return
    grow = end_fd - base_fd
    if grow > args.max_fd_growth:
        rep.case("fd_drift", "FAIL", "open fds grew from %d to %d after the "
                 "warm-up (limit +%d): mapping or session fds leak" % (
                     base_fd, end_fd, args.max_fd_growth))
    else:
        rep.case("fd_drift", "PASS", "open fds %d -> %d (limit +%d)" % (
            base_fd, end_fd, args.max_fd_growth))
    rgrow = end_rss - base_rss
    if args.max_rss_growth_kb and rgrow > args.max_rss_growth_kb:
        rep.case("rss_drift", "FAIL", "VmRSS grew by %d kB after the warm-up "
                 "(limit %d kB)" % (rgrow, args.max_rss_growth_kb))
    else:
        rep.case("rss_drift", "PASS", "VmRSS %d -> %d kB (limit %s)" % (
            base_rss, end_rss, "%d kB" % args.max_rss_growth_kb
            if args.max_rss_growth_kb else "none"))


def stats(values):
    vals = sorted(values)
    cnt = len(vals)
    med = vals[cnt // 2] if cnt % 2 else (vals[cnt // 2 - 1] + vals[cnt // 2]) / 2
    p90 = vals[min(cnt - 1, int(cnt * 0.9))]
    return vals[0], med, p90, vals[-1]


def mode_kpi(sess, args, rep):
    """fastrpc_mmap and fastrpc_munmap latency per buffer size."""
    for size in args.sizes:
        buf = Buf(sess.api, size)
        name = "%dk" % (size // 1024)
        if not buf.ok():
            rep.case("latency_" + name, "FAIL", "rpcmem_alloc(%d) failed" % size)
            continue
        try:
            buf.fill(size // PAGE)
            maps, unmaps = [], []
            bad = None
            for idx in range(args.warmup + args.samples):
                t0 = time.monotonic_ns()
                rc = sess.mmap(buf)
                t1 = time.monotonic_ns()
                if rc:
                    bad = "fastrpc_mmap returned %s" % aee(rc)
                    break
                if idx == 0:
                    bad = sess.verify(buf)
                    if bad:
                        sess.munmap(buf)
                        break
                t2 = time.monotonic_ns()
                rc = sess.munmap(buf)
                t3 = time.monotonic_ns()
                if rc:
                    bad = "fastrpc_munmap returned %s" % aee(rc)
                    break
                if idx >= args.warmup:
                    maps.append((t1 - t0) / 1000.0)
                    unmaps.append((t3 - t2) / 1000.0)
            if bad:
                rep.case("latency_" + name, "FAIL", bad)
                continue
            mmin, mmed, mp90, mmax = stats(maps)
            umin, umed, up90, umax = stats(unmaps)
            rep.kpi("map_us_" + name, "samples=%d min=%.1f median=%.1f p90=%.1f"
                    " max=%.1f" % (len(maps), mmin, mmed, mp90, mmax))
            rep.kpi("unmap_us_" + name, "samples=%d min=%.1f median=%.1f "
                    "p90=%.1f max=%.1f" % (len(unmaps), umin, umed, up90, umax))
            goal_bad = []
            if args.goal_map_us and mmed > args.goal_map_us:
                goal_bad.append("map median %.1f us > goal %d us" % (
                    mmed, args.goal_map_us))
            if args.goal_unmap_us and umed > args.goal_unmap_us:
                goal_bad.append("unmap median %.1f us > goal %d us" % (
                    umed, args.goal_unmap_us))
            if goal_bad:
                rep.case("latency_" + name, "FAIL", "; ".join(goal_bad))
            else:
                rep.case("latency_" + name, "PASS", "map median %.1f us, unmap "
                         "median %.1f us over %d samples (goals: map %s, unmap "
                         "%s)" % (mmed, umed, len(maps),
                                  args.goal_map_us or "none",
                                  args.goal_unmap_us or "none"))
        finally:
            buf.free()


def size_list(text):
    out = []
    for word in text.replace(",", " ").split():
        if not word.isdigit() or int(word) == 0:
            raise argparse.ArgumentTypeError("sizes are KiB counts, got %r"
                                             % word)
        out.append(int(word) * 1024)
    if not out:
        raise argparse.ArgumentTypeError("empty size list")
    return out


def main(argv):
    par = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    par.add_argument("--rpc-lib", required=True)
    par.add_argument("--calc-lib", required=True)
    par.add_argument("--hap-lib", default="")
    par.add_argument("--domain", type=int, required=True)
    par.add_argument("--uri-suffix", required=True)
    par.add_argument("--unsigned", type=int, choices=(0, 1), default=0)
    par.add_argument("--mode", required=True, choices=(
        "api", "coherency", "fragmented", "exhaustion", "concurrency",
        "capacity", "stability", "kpi"))
    par.add_argument("--report", required=True)
    par.add_argument("--label", default="")
    par.add_argument("--sizes", type=size_list, default=None,
                     help="buffer sizes in KiB")
    par.add_argument("--size-kb", type=int, default=1024)
    par.add_argument("--rounds", type=int, default=16)
    par.add_argument("--buffers", type=int, default=48)
    par.add_argument("--seed", type=int, default=1)
    par.add_argument("--final-size-kb", type=int, default=4096)
    par.add_argument("--chunk-kb", type=int, default=16384)
    par.add_argument("--max-mb", type=int, default=6144)
    par.add_argument("--mem-percent", type=int, default=50)
    par.add_argument("--workers", type=int, default=4)
    par.add_argument("--threads", type=int, default=2)
    par.add_argument("--deadline", type=int, default=0,
                     help="seconds after which a concurrency worker ends")
    par.add_argument("--iterations", type=int, default=300)
    par.add_argument("--duration", type=int, default=0)
    par.add_argument("--reopen-every", type=int, default=50)
    par.add_argument("--warmup", type=int, default=10)
    par.add_argument("--max-fd-growth", type=int, default=2)
    par.add_argument("--max-rss-growth-kb", type=int, default=0)
    par.add_argument("--samples", type=int, default=30)
    par.add_argument("--goal-map-us", type=int, default=0)
    par.add_argument("--goal-unmap-us", type=int, default=0)
    args = par.parse_args(argv)
    args.size = args.size_kb * 1024
    args.final_size = args.final_size_kb * 1024
    args.hap = bool(args.hap_lib)
    if args.sizes is None:
        args.sizes = {"kpi": [4 * 1024, 1024 * 1024, 16 * 1024 * 1024],
                      "concurrency": [4 * 1024, 64 * 1024, 1024 * 1024],
                      "stability": [4 * 1024, 68 * 1024, 1024 * 1024,
                                    4 * 1024 * 1024]}.get(
                          args.mode, [4 * 1024, 68 * 1024, 1024 * 1024,
                                      8 * 1024 * 1024])
    rep = Report(args.report, args.label or "domain=%d unsigned=%d" % (
        args.domain, args.unsigned))
    print("[INFO] mode=%s rpc_lib=%s calc_lib=%s hap_lib=%s domain=%d uri=%s "
          "unsigned=%d page=%d sizes=%s" % (
              args.mode, args.rpc_lib, args.calc_lib, args.hap_lib or "none",
              args.domain, args.uri_suffix, args.unsigned, PAGE,
              ",".join(str(s // 1024) + "k" for s in args.sizes)), flush=True)
    if args.mode == "concurrency":
        # Fork before any FastRPC library is loaded: a child must not inherit
        # the parent's session or library threads.
        mode_concurrency(args, rep)
        return rep.finish()
    if args.mode == "capacity":
        return rep.finish(*(mode_capacity(args, rep) or ()))
    try:
        api = Api(args.rpc_lib, args.calc_lib, args.hap_lib or None)
    except OSError as exc:
        return rep.finish("FAIL", "cannot load the FastRPC libraries: %s" % exc)
    except AttributeError as exc:
        return rep.finish("FAIL", "a FastRPC API symbol is missing: %s" % exc)
    sess = Session(api, args.domain, args.uri_suffix, args.unsigned)
    why = sess.open()
    if why:
        return rep.finish("FAIL", "cannot open a DSP session: %s" % why)
    try:
        if not probe_support(sess, rep):
            return rep.finish()
        {"api": mode_api, "coherency": mode_coherency,
         "fragmented": mode_fragmented, "exhaustion": mode_exhaustion,
         "stability": mode_stability, "kpi": mode_kpi}[args.mode](
             sess, args, rep)
    finally:
        sess.close()
    if args.mode == "exhaustion" and rep.counts["FAIL"] == 0 and \
            any(k == "case.clean_refusal" and v.startswith("SKIP")
                for k, v in rep.rows):
        return rep.finish("SKIP", rep.first["SKIP"])
    return rep.finish()


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except BrokenPipeError:
        sys.exit(1)
    except KeyboardInterrupt:
        sys.exit(errno.EINTR)
