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
      closing the shm fd. Every round after the first proves that the
      previous release returned the pages to the TEE driver. When MIN_RANGES
      is positive, the last size must span at least that many physically
      discontiguous ranges (read from /proc/self/pagemap, needs
      CAP_SYS_ADMIN), so the registration needs a fragmented descriptor.

reclaim prints "tee-shm-reclaim-open pass" after opening DEVICE and then
"tee-shm-reclaim-<PAGES>p pass|fail" per size, the line contract of the
OpenBootStack tee-shm-reclaim helper, with timing and errors on stderr. It
exits 0 when every size passed, 1 on a failure and 77, before any result
line, when the TEE does not advertise TEE_GEN_CAP_REG_MEM.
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
SHM_REGISTER = struct.Struct("=QQIi")


def ioc(direction, number, size):
    """Encode an asm-generic ioctl number (dir 2 bits, size 14 bits)."""
    return (direction << 30) | (size << 16) | (TEE_IOC_MAGIC << 8) | number


TEE_IOC_VERSION = ioc(2, 0, VERSION.size)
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
        for page in range(pages):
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
        ids = set()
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
            ids.add(shm_id)
            started = time.monotonic()
            os.close(shm_fd)
            release_us.append((time.monotonic() - started) * 1e6)
            for page in (0, pages - 1):
                if buffer[page * page_size:(page + 1) * page_size] != pattern:
                    return f"round {round_index}: buffer page {page} changed across register and release"
            if open_count() != baseline:
                return f"round {round_index}: released shm fd is still open"
        print(f"pages={pages} rounds={rounds} distinct_ids={len(ids)} "
              f"register_us median={statistics.median(register_us):.1f} max={max(register_us):.1f} "
              f"release_us median={statistics.median(release_us):.1f} max={max(release_us):.1f}",
              file=sys.stderr)
        return None
    finally:
        del anchor
        buffer.close()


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
