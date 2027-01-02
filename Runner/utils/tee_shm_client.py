#!/usr/bin/env python3
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
"""TEE shared-memory client for images without a dedicated registration tool.

Uses the generic TEE uAPI of include/uapi/linux/tee.h directly:

  caps DEVICE
      print "impl_id=N impl_caps=0xX gen_caps=0xY reg_mem=yes|no" from
      TEE_IOC_VERSION
  reclaim DEVICE ROUNDS MIN_RANGES PAGES...
      for each PAGES size, map an anonymous buffer, fill it with a pattern,
      then ROUNDS times register it with TEE_IOC_SHM_REGISTER, check the
      returned shm fd and id, check the buffer content and release it by
      closing the shm fd. The TEE core allocates shm ids from the lowest free
      IDR slot and removes an id only when the last reference drops, right
      before it unregisters and unpins the pages, so the size fails when no
      round reuses the id of the round before it, or when too many rounds
      get an id above every earlier one (leak_bound). Unregister and FF-A
      reclaim errors are only logged by the kernel, the caller scans the
      kernel log for them. When MIN_RANGES
      is positive, the last size must span at least that many physically
      discontiguous ranges (read from /proc/self/pagemap, needs
      CAP_SYS_ADMIN), so the registration needs a fragmented descriptor.
      The pages are faulted in even first, then odd, so that neighbouring
      pages are not physically contiguous.

  alloc DEVICE ROUNDS CHURN PAGES...
      for each PAGES size, ROUNDS times allocate driver shared memory with
      TEE_IOC_SHM_ALLOC, map the returned shm fd twice, check that the new
      buffer is zeroed, write a round pattern through one mapping and read it
      back through the other, then unmap and close it. As in reclaim, the
      size fails on the id reuse and leak_bound checks. Then one
      buffer is closed while still mapped: it must stay readable, and a new
      allocation must not get its id until it is unmapped. When CHURN is
      positive, CHURN more one-page allocations are released at once, so a
      driver that leaks a secure-world registration per buffer (the QTEE SHM
      bridge) runs out of them. Works on every TEE with a shared-memory pool,
      TEE_GEN_CAP_REG_MEM is not needed.

reclaim prints "tee-shm-reclaim-open pass" after opening DEVICE and then
"tee-shm-reclaim-<PAGES>p pass|fail" per size, the line contract of the
OpenBootStack tee-shm-reclaim helper, with timing and errors on stderr. It
exits 0 when every size passed, 1 on a failure and 77, before any result
line, when the TEE does not advertise TEE_GEN_CAP_REG_MEM.

alloc prints "tee-shm-alloc-open pass", then "tee-shm-alloc-<PAGES>p
pass|fail" per size and, when CHURN is positive, "tee-shm-alloc-churn
pass|fail", with ids, timing and errors on stderr. It exits 0 when every
line passed and 1 otherwise.
"""

import ctypes
import errno
import fcntl
import mmap
import os
import statistics
import struct
import sys
import time

TEE_IOC_MAGIC = 0xA4
TEE_GEN_CAP_REG_MEM = 1 << 2
IMPL_NAMES = {1: "OP-TEE", 2: "AMD-TEE", 3: "TS-TEE", 4: "QTEE"}

VERSION = struct.Struct("=III")
SHM_ALLOC = struct.Struct("=QIi")
SHM_REGISTER = struct.Struct("=QQIi")


def ioc(direction, number, size):
    """Encode an asm-generic ioctl number (dir 2 bits, size 14 bits)."""
    return (direction << 30) | (size << 16) | (TEE_IOC_MAGIC << 8) | number


TEE_IOC_VERSION = ioc(2, 0, VERSION.size)
TEE_IOC_SHM_ALLOC = ioc(3, 1, SHM_ALLOC.size)
TEE_IOC_SHM_REGISTER = ioc(3, 9, SHM_REGISTER.size)


def error_text(error):
    name = errno.errorcode.get(error.errno, str(error.errno))
    return f"{name}: {error.strerror}"


def version(fd):
    data = bytearray(VERSION.size)
    fcntl.ioctl(fd, TEE_IOC_VERSION, data, True)
    return VERSION.unpack(data)


def open_count():
    return len(os.listdir("/proc/self/fd"))


def leak_bound(ids):
    """Return an error when too many rounds got an id above every earlier one, else None.

    The lowest free id comes back after each release, so on a quiet device
    only the first round sets a new maximum. Each leaked buffer keeps its id
    and pushes a later round to a new maximum. Other clients of the device
    can take a freed id now and then, so allow max(2, rounds // 4).
    """
    highest = 0
    new_highs = 0
    for shm_id in ids:
        if shm_id > highest:
            highest = shm_id
            new_highs += 1
    allowed = max(2, len(ids) // 4)
    if new_highs > allowed:
        return (f"{new_highs} of {len(ids)} rounds got an id above every earlier one (allowed {allowed}), "
                "released buffers keep their ids")
    return None


def physical_ranges(address, pages, page_size):
    """Count runs of physically contiguous PFNs backing the buffer."""
    with open("/proc/self/pagemap", "rb") as pagemap:
        pagemap.seek((address // page_size) * 8)
        raw = pagemap.read(pages * 8)
    if len(raw) != pages * 8:
        raise OSError(errno.EIO, "short /proc/self/pagemap read")
    ranges = 0
    previous = None
    for (entry,) in struct.iter_unpack("=Q", raw):
        if not entry & (1 << 63):
            raise OSError(errno.EFAULT, "buffer page is not present")
        pfn = entry & ((1 << 55) - 1)
        if pfn == 0:
            raise OSError(errno.EPERM, "pagemap hides PFNs, run with CAP_SYS_ADMIN")
        if previous is None or pfn != previous + 1:
            ranges += 1
        previous = pfn
    return ranges


def reclaim_size(fd, pages, rounds, min_ranges, page_size):
    """Register and release one buffer size ROUNDS times, return an error or None."""
    size = pages * page_size
    buffer = mmap.mmap(-1, size, mmap.MAP_PRIVATE | mmap.MAP_ANONYMOUS,
                       mmap.PROT_READ | mmap.PROT_WRITE)
    anchor = ctypes.c_char.from_buffer(buffer)
    try:
        address = ctypes.addressof(anchor)
        pattern = bytes((index * 7 + pages) & 0xFF for index in range(page_size))
        # Fault the even pages first, then the odd ones, so that neighbouring
        # pages are not physically contiguous and a large buffer needs a
        # descriptor with many ranges (fragmented over FF-A).
        for page in list(range(0, pages, 2)) + list(range(1, pages, 2)):
            buffer[page * page_size:(page + 1) * page_size] = pattern
        if min_ranges:
            ranges = physical_ranges(address, pages, page_size)
            print(f"pages={pages} physical_ranges={ranges} required>={min_ranges}", file=sys.stderr)
            if ranges < min_ranges:
                return (f"buffer spans {ranges} physical ranges, fewer than {min_ranges}, "
                        "use a larger final size or a fragmented-memory target")
        baseline = open_count()
        register_us = []
        release_us = []
        ids = []
        previous_id = None
        reused = 0
        for round_index in range(1, rounds + 1):
            data = bytearray(SHM_REGISTER.pack(address, size, 0, 0))
            started = time.monotonic()
            try:
                shm_fd = fcntl.ioctl(fd, TEE_IOC_SHM_REGISTER, data, True)
            except OSError as error:
                return f"round {round_index}: TEE_IOC_SHM_REGISTER failed, {error_text(error)}"
            register_us.append((time.monotonic() - started) * 1e6)
            _, length, _, shm_id = SHM_REGISTER.unpack(data)
            if shm_fd < 0 or shm_id < 0 or length < size:
                if shm_fd >= 0:
                    os.close(shm_fd)
                return (f"round {round_index}: register returned fd={shm_fd} id={shm_id} "
                        f"length={length} for size={size}")
            ids.append(shm_id)
            if shm_id == previous_id:
                reused += 1
            previous_id = shm_id
            started = time.monotonic()
            os.close(shm_fd)
            release_us.append((time.monotonic() - started) * 1e6)
            for page in (0, pages - 1):
                if buffer[page * page_size:(page + 1) * page_size] != pattern:
                    return f"round {round_index}: buffer page {page} changed across register and release"
            if open_count() != baseline:
                return f"round {round_index}: released shm fd is still open"
        print(f"pages={pages} rounds={rounds} distinct_ids={len(set(ids))} reused_ids={reused} "
              f"register_us median={statistics.median(register_us):.1f} max={max(register_us):.1f} "
              f"release_us median={statistics.median(release_us):.1f} max={max(release_us):.1f}",
              file=sys.stderr)
        if not reused:
            # A leaked reference keeps the id allocated, so every round gets
            # a new one. Another client of the same device can take a freed
            # id now and then, but not between every pair of rounds.
            return (f"no round reused the shm id of the previous round (ids {sorted(set(ids))}), "
                    "the released registrations were not freed by the TEE core")
        return leak_bound(ids)
    finally:
        del anchor
        buffer.close()


class SharedMapping:
    """A MAP_SHARED view of a shm fd through libc, so no hidden fd duplicate keeps the shm alive."""

    libc = None

    def __init__(self, fd, size):
        if SharedMapping.libc is None:
            libc = ctypes.CDLL(None, use_errno=True)
            libc.mmap.restype = ctypes.c_void_p
            libc.mmap.argtypes = [ctypes.c_void_p, ctypes.c_size_t, ctypes.c_int, ctypes.c_int,
                                  ctypes.c_int, ctypes.c_long]
            libc.munmap.restype = ctypes.c_int
            libc.munmap.argtypes = [ctypes.c_void_p, ctypes.c_size_t]
            SharedMapping.libc = libc
        address = self.libc.mmap(None, size, mmap.PROT_READ | mmap.PROT_WRITE, mmap.MAP_SHARED, fd, 0)
        if address in (None, ctypes.c_void_p(-1).value):
            error = ctypes.get_errno()
            raise OSError(error, f"mmap of shm fd failed: {os.strerror(error)}")
        self.address = address
        self.size = size

    def write(self, data):
        ctypes.memmove(self.address, data, len(data))

    def read(self):
        return ctypes.string_at(self.address, self.size)

    def close(self):
        if self.address is not None:
            if self.libc.munmap(self.address, self.size):
                error = ctypes.get_errno()
                raise OSError(error, f"munmap failed: {os.strerror(error)}")
            self.address = None


def shm_alloc(fd, size):
    """TEE_IOC_SHM_ALLOC: return (shm fd, shm id, allocated size)."""
    data = bytearray(SHM_ALLOC.pack(size, 0, 0))
    shm_fd = fcntl.ioctl(fd, TEE_IOC_SHM_ALLOC, data, True)
    length, _, shm_id = SHM_ALLOC.unpack(data)
    if shm_fd < 0 or shm_id < 1 or length < size:
        if shm_fd >= 0:
            os.close(shm_fd)
        raise OSError(errno.EPROTO, f"alloc returned fd={shm_fd} id={shm_id} length={length} for size={size}")
    return shm_fd, shm_id, length


def round_pattern(pages, round_index, page_size):
    page = bytes((index * 7 + round_index * 13 + pages) & 0xFF for index in range(page_size))
    return page * pages


def first_difference(actual, expected):
    for offset in range(0, len(expected), 4096):
        if actual[offset:offset + 4096] != expected[offset:offset + 4096]:
            return offset
    return None


def alloc_size(fd, pages, rounds, page_size):
    """Allocate, map, check and release one buffer size ROUNDS times, return an error or None."""
    size = pages * page_size
    zero = bytes(size)
    baseline = open_count()
    alloc_us = []
    release_us = []
    ids = []
    reused = 0
    for round_index in range(1, rounds + 1):
        started = time.monotonic()
        try:
            shm_fd, shm_id, length = shm_alloc(fd, size)
        except OSError as error:
            return f"round {round_index}: TEE_IOC_SHM_ALLOC of {size} bytes failed, {error_text(error)}"
        alloc_us.append((time.monotonic() - started) * 1e6)
        views = []
        try:
            views.append(SharedMapping(shm_fd, size))
            views.append(SharedMapping(shm_fd, size))
            offset = first_difference(views[0].read(), zero)
            if offset is not None:
                return (f"round {round_index}: new shm id={shm_id} is not zeroed at offset {offset}, "
                        "the pool handed out memory with earlier content")
            pattern = round_pattern(pages, round_index, page_size)
            views[0].write(pattern)
            offset = first_difference(views[1].read(), pattern)
            if offset is not None:
                return (f"round {round_index}: shm id={shm_id} reads back wrong data at offset {offset} "
                        "through its second mapping")
        except OSError as error:
            return f"round {round_index}: shm id={shm_id} length={length}: {error_text(error)}"
        finally:
            for view in views:
                view.close()
            started = time.monotonic()
            os.close(shm_fd)
            release_us.append((time.monotonic() - started) * 1e6)
        if ids and shm_id == ids[-1]:
            reused += 1
        ids.append(shm_id)
        if open_count() != baseline:
            return f"round {round_index}: released shm fd is still open"
    print(f"pages={pages} rounds={rounds} ids={ids[:8]}{'...' if len(ids) > 8 else ''} "
          f"distinct_ids={len(set(ids))} reused_ids={reused} "
          f"alloc_us median={statistics.median(alloc_us):.1f} max={max(alloc_us):.1f} "
          f"release_us median={statistics.median(release_us):.1f} max={max(release_us):.1f}",
          file=sys.stderr)
    if rounds > 1 and not reused:
        return (f"no round reused the shm id of the previous round (ids {sorted(set(ids))}), "
                "the released buffers were not freed by the TEE core")
    problem = leak_bound(ids)
    if problem:
        return f"{problem}, ids {ids}"
    return mapped_release(fd, pages, page_size, baseline)


def mapped_release(fd, pages, page_size, baseline):
    """Close a shm fd while it is mapped: the buffer must live until the unmap."""
    size = pages * page_size
    pattern = round_pattern(pages, 0, page_size)
    try:
        shm_fd, held_id, _ = shm_alloc(fd, size)
    except OSError as error:
        return f"mapped release: TEE_IOC_SHM_ALLOC failed, {error_text(error)}"
    try:
        view = SharedMapping(shm_fd, size)
    except OSError as error:
        os.close(shm_fd)
        return f"mapped release: shm id={held_id}: {error_text(error)}"
    try:
        view.write(pattern)
        os.close(shm_fd)
        try:
            other_fd, other_id, _ = shm_alloc(fd, page_size)
        except OSError as error:
            return f"mapped release: allocation next to the mapped shm id={held_id} failed, {error_text(error)}"
        os.close(other_fd)
        if other_id == held_id:
            return (f"mapped release: shm id={held_id} was handed out again while its closed fd "
                    "was still mapped, the buffer was freed under a live mapping")
        offset = first_difference(view.read(), pattern)
        if offset is not None:
            return f"mapped release: shm id={held_id} changed at offset {offset} after its fd was closed"
    finally:
        view.close()
    if open_count() != baseline:
        return "mapped release: a shm fd is still open after the unmap"
    print(f"pages={pages} mapped_release held_id={held_id} next_id={other_id} unmapped", file=sys.stderr)
    return None


def alloc_churn(fd, churn, page_size):
    """CHURN one-page allocations released at once: a leaked registration per buffer exhausts its table."""
    baseline = open_count()
    previous_id = None
    reused = 0
    ids = []
    alloc_us = []
    for round_index in range(1, churn + 1):
        started = time.monotonic()
        try:
            shm_fd, shm_id, _ = shm_alloc(fd, page_size)
        except OSError as error:
            return (f"churn round {round_index} of {churn}: TEE_IOC_SHM_ALLOC failed, {error_text(error)}, "
                    f"after {round_index - 1} allocate and release cycles with one buffer live at a time")
        alloc_us.append((time.monotonic() - started) * 1e6)
        os.close(shm_fd)
        ids.append(shm_id)
        if shm_id == previous_id:
            reused += 1
        previous_id = shm_id
    print(f"churn={churn} distinct_ids={len(set(ids))} reused_ids={reused} max_id={max(ids)} "
          f"alloc_us median={statistics.median(alloc_us):.1f} max={max(alloc_us):.1f}", file=sys.stderr)
    if open_count() != baseline:
        return "churn: released shm fds are still open"
    if churn > 1 and not reused:
        return f"churn: no allocation reused the id of the one before it (max id {max(ids)})"
    problem = leak_bound(ids)
    return f"churn: {problem}" if problem else None


def command_alloc(device, rounds, churn, sizes):
    page_size = os.sysconf("SC_PAGE_SIZE")
    fd = os.open(device, os.O_RDWR)
    try:
        impl_id, _, gen_caps = version(fd)
        print(f"{device}: impl_id={impl_id} ({IMPL_NAMES.get(impl_id, 'unknown')}) gen_caps={gen_caps:#x} "
              f"page_size={page_size}", file=sys.stderr)
        print("tee-shm-alloc-open pass", flush=True)
        failed = False
        for pages in sizes:
            try:
                problem = alloc_size(fd, pages, rounds, page_size)
            except OSError as error:
                problem = error_text(error)
            if problem:
                print(f"pages={pages}: {problem}", file=sys.stderr)
                failed = True
            print(f"tee-shm-alloc-{pages}p {'fail' if problem else 'pass'}", flush=True)
        if churn:
            try:
                problem = alloc_churn(fd, churn, page_size)
            except OSError as error:
                problem = error_text(error)
            if problem:
                print(problem, file=sys.stderr)
                failed = True
            print(f"tee-shm-alloc-churn {'fail' if problem else 'pass'}", flush=True)
        return 1 if failed else 0
    finally:
        os.close(fd)


def command_caps(device):
    fd = os.open(device, os.O_RDWR)
    try:
        impl_id, impl_caps, gen_caps = version(fd)
    finally:
        os.close(fd)
    print(f"impl_id={impl_id} impl={IMPL_NAMES.get(impl_id, 'unknown')} impl_caps={impl_caps:#x} "
          f"gen_caps={gen_caps:#x} reg_mem={'yes' if gen_caps & TEE_GEN_CAP_REG_MEM else 'no'}")
    return 0


def command_reclaim(device, rounds, min_ranges, sizes):
    page_size = os.sysconf("SC_PAGE_SIZE")
    fd = os.open(device, os.O_RDWR)
    try:
        impl_id, _, gen_caps = version(fd)
        if not gen_caps & TEE_GEN_CAP_REG_MEM:
            print(f"{device}: no TEE_GEN_CAP_REG_MEM, impl_id={impl_id} "
                  f"({IMPL_NAMES.get(impl_id, 'unknown')}) gen_caps={gen_caps:#x}", file=sys.stderr)
            return 77
        print("tee-shm-reclaim-open pass", flush=True)
        failed = False
        for index, pages in enumerate(sizes):
            required = min_ranges if index == len(sizes) - 1 else 0
            try:
                problem = reclaim_size(fd, pages, rounds, required, page_size)
            except OSError as error:
                problem = error_text(error)
            if problem:
                print(f"pages={pages}: {problem}", file=sys.stderr)
                failed = True
            print(f"tee-shm-reclaim-{pages}p {'fail' if problem else 'pass'}", flush=True)
        return 1 if failed else 0
    finally:
        os.close(fd)


def main(argv):
    try:
        if len(argv) == 2 and argv[0] == "caps":
            return command_caps(argv[1])
        if len(argv) >= 5 and argv[0] == "reclaim":
            numbers = [int(value, 10) for value in argv[2:]]
            if numbers[0] < 1 or numbers[1] < 0 or any(value < 1 for value in numbers[2:]):
                raise ValueError("ROUNDS and PAGES must be positive, MIN_RANGES nonnegative")
            return command_reclaim(argv[1], numbers[0], numbers[1], numbers[2:])
        if len(argv) >= 5 and argv[0] == "alloc":
            numbers = [int(value, 10) for value in argv[2:]]
            if numbers[0] < 1 or numbers[1] < 0 or any(value < 1 for value in numbers[2:]):
                raise ValueError("ROUNDS and PAGES must be positive, CHURN nonnegative")
            return command_alloc(argv[1], numbers[0], numbers[1], numbers[2:])
    except ValueError as error:
        print(f"invalid argument: {error}", file=sys.stderr)
        return 2
    except OSError as error:
        print(f"{error_text(error)}", file=sys.stderr)
        return 1
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
