#!/usr/bin/env python3
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
"""Run a tiny AArch64 guest on one KVM vCPU and check its exits.

Uses only the KVM uAPI of include/uapi/linux/kvm.h through /dev/kvm, without
a VMM, guest kernel or other assets. The client creates a VM, maps one guest
RAM slot holding the guest code below, creates and initializes one vCPU with
PSCI 0.2, sets its PC and drives KVM_RUN until the guest powers off:

  str  w2, [x1]       MMIO write exit, 4 bytes of 0x5a5ac0de at MMIO_BASE
  ldr  w3, [x1, #4]   MMIO read exit at MMIO_BASE + 4, the client returns a
                      cookie that KVM loads into w3
  str  w3, [x1, #8]   MMIO write exit at MMIO_BASE + 8 carrying that cookie
  mov  w4, w3         keep the cookie outside the SMCCC result registers
  hvc  #0             PSCI SYSTEM_OFF, KVM_EXIT_SYSTEM_EVENT of type SHUTDOWN

Each exit must have the expected reason, address, length, direction and
data, and after the last one the vCPU PC must follow the HVC and x4 must hold
the cookie. x0-x3 are not checked, KVM writes the SMCCC return values there. The MMIO base lies outside every memory slot, so the accesses
trap to the host. A guest that loops or stalls is stopped by --timeout.

Output lines:
  kvm: api=<n> vcpu_mmap=<bytes> target=<n> ram=<gpa>+<bytes> mmio=<gpa>
  exit <n> <reason> ...
  kvm-vcpu-exit: PASS | kvm-vcpu-exit: FAIL <reason> | kvm-vcpu-exit: SKIP <reason>
Exit status: 0 pass, 1 fail, 2 prerequisite unavailable.
"""

import argparse
import errno
import fcntl
import mmap
import os
import platform
import signal
import struct
import sys

try:
    import ctypes
except ImportError:  # Minimal images may package ctypes separately.
    ctypes = None

PASS = 0
FAIL = 1
SKIP = 2

KVMIO = 0xAE


def _io(number):
    return (KVMIO << 8) | number


def _iow(number, size):
    return (1 << 30) | (size << 16) | (KVMIO << 8) | number


def _ior(number, size):
    return (2 << 30) | (size << 16) | (KVMIO << 8) | number


KVM_API_VERSION = 12
KVM_GET_API_VERSION = _io(0x00)
KVM_CREATE_VM = _io(0x01)
KVM_CHECK_EXTENSION = _io(0x03)
KVM_GET_VCPU_MMAP_SIZE = _io(0x04)
KVM_CREATE_VCPU = _io(0x41)
MEMORY_REGION = struct.Struct("<IIQQQ")
KVM_SET_USER_MEMORY_REGION = _iow(0x46, MEMORY_REGION.size)
KVM_RUN = _io(0x80)
ONE_REG = struct.Struct("<QQ")
KVM_GET_ONE_REG = _iow(0xAB, ONE_REG.size)
KVM_SET_ONE_REG = _iow(0xAC, ONE_REG.size)
VCPU_INIT = struct.Struct("<I7I")
KVM_ARM_VCPU_INIT = _iow(0xAE, VCPU_INIT.size)
KVM_ARM_PREFERRED_TARGET = _ior(0xAF, VCPU_INIT.size)

KVM_CAP_USER_MEMORY = 3
KVM_CAP_ARM_PSCI_0_2 = 102
KVM_ARM_VCPU_PSCI_0_2 = 2

EXIT_NAMES = {
    0: "UNKNOWN", 1: "EXCEPTION", 2: "IO", 3: "HYPERCALL", 4: "DEBUG",
    5: "HLT", 6: "MMIO", 8: "SHUTDOWN", 9: "FAIL_ENTRY", 10: "INTR",
    17: "INTERNAL_ERROR", 24: "SYSTEM_EVENT", 28: "ARM_NISV",
}
KVM_EXIT_MMIO = 6
KVM_EXIT_SYSTEM_EVENT = 24
KVM_SYSTEM_EVENT_SHUTDOWN = 1

# struct kvm_run: exit_reason at offset 8, the exit union at offset 32.
RUN_EXIT_REASON = 8
RUN_MMIO_ADDR = 32
RUN_MMIO_DATA = 40
RUN_MMIO_LEN = 48
RUN_MMIO_WRITE = 52
RUN_EVENT_TYPE = 32

# KVM_REG_ARM64 | KVM_REG_SIZE_U64 | KVM_REG_ARM_CORE, indexed by the 32-bit
# word offset of the field in struct kvm_regs (user_pt_regs first).
REG_CORE = 0x6030000000100000
REG_X4 = REG_CORE | (4 * 8 // 4)
REG_PC = REG_CORE | (32 * 8 // 4)

RAM_BASE = 0x80000000
RAM_SIZE = 0x10000
MMIO_BASE = 0x10000000
WRITE_PATTERN = 0x5A5AC0DE
READ_COOKIE = 0x13579BDF
PSCI_0_2_FN_SYSTEM_OFF = 0x84000008

# Little-endian A64 encodings, cross-checked with GNU as/objdump.
GUEST_CODE = (
    0xD2A20001,  # movz x1, #0x1000, lsl #16      x1 = MMIO_BASE
    0x52981BC2,  # movz w2, #0xc0de
    0x72AB4B42,  # movk w2, #0x5a5a, lsl #16      w2 = WRITE_PATTERN
    0xB9000022,  # str  w2, [x1]
    0xB9400423,  # ldr  w3, [x1, #4]
    0xB9000823,  # str  w3, [x1, #8]
    0x2A0303E4,  # mov  w4, w3
    0x52800100,  # movz w0, #0x8
    0x72B08000,  # movk w0, #0x8400, lsl #16      w0 = PSCI SYSTEM_OFF
    0xD4000002,  # hvc  #0
    0x14000000,  # b    .
)
HVC_OFFSET = 9 * 4


class Unavailable(Exception):
    """A host prerequisite for the vCPU run is absent."""


class Failure(Exception):
    """The vCPU run executed and did not meet its criteria."""


class Expired(Exception):
    """The guest did not reach its final exit before the deadline."""


def ioctl(fd, request, arg, step):
    try:
        return fcntl.ioctl(fd, request, arg)
    except OSError as exc:
        raise Failure("%s failed errno=%s (%s)" % (step, errno.errorcode.get(exc.errno, exc.errno),
                                                   exc.strerror)) from exc


def one_reg(vcpu, request, reg, value=0):
    """Get or set one 64-bit core register through a user buffer."""
    buffer = bytearray(struct.pack("<Q", value))
    holder = (ctypes.c_char * len(buffer)).from_buffer(buffer)
    ioctl(vcpu, request, ONE_REG.pack(reg, ctypes.addressof(holder)),
          "KVM_%s_ONE_REG(0x%x)" % ("GET" if request == KVM_GET_ONE_REG else "SET", reg))
    del holder
    return struct.unpack("<Q", buffer)[0]


def run_once(vcpu, run, number):
    """Enter the guest once and return the exit reason with its name."""
    ioctl(vcpu, KVM_RUN, 0, "KVM_RUN for exit %d" % number)
    reason = struct.unpack_from("<I", run, RUN_EXIT_REASON)[0]
    return reason, EXIT_NAMES.get(reason, "reason-%d" % reason)


def expect_mmio(vcpu, run, number, address, is_write, data=None, reply=None):
    reason, name = run_once(vcpu, run, number)
    if reason != KVM_EXIT_MMIO:
        raise Failure("exit %d is %s, expected MMIO %s at 0x%x"
                      % (number, name, "write" if is_write else "read", address))
    phys = struct.unpack_from("<Q", run, RUN_MMIO_ADDR)[0]
    length = struct.unpack_from("<I", run, RUN_MMIO_LEN)[0]
    write = run[RUN_MMIO_WRITE]
    value = struct.unpack_from("<I", run, RUN_MMIO_DATA)[0] if length == 4 else None
    print("exit %d MMIO %s addr=0x%x len=%d data=%s" % (
        number, "write" if write else "read", phys, length,
        "0x%08x" % value if write and value is not None else "-"))
    if phys != address or length != 4 or bool(write) != is_write:
        raise Failure("exit %d MMIO addr=0x%x len=%d write=%d, expected addr=0x%x len=4 write=%d"
                      % (number, phys, length, write, address, is_write))
    if is_write and value != data:
        raise Failure("exit %d MMIO write data=0x%08x, expected 0x%08x" % (number, value, data))
    if not is_write:
        struct.pack_into("<I", run, RUN_MMIO_DATA, reply)


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--device", default="/dev/kvm", help="KVM character device")
    parser.add_argument("--timeout", type=int, default=30,
                        help="seconds allowed for the guest to reach its last exit")
    args = parser.parse_args()
    if not 1 <= args.timeout <= 3600:
        print("kvm-vcpu-exit: FAIL --timeout must be 1..3600 seconds")
        return FAIL

    def expire(signum, frame):
        raise Expired()

    try:
        if ctypes is None:
            raise Unavailable("python3 ctypes is not provided by the image")
        if platform.machine() not in ("aarch64", "arm64"):
            raise Unavailable("the guest code is AArch64, host machine=%s" % platform.machine())
        try:
            kvm = os.open(args.device, os.O_RDWR | os.O_CLOEXEC)
        except OSError as exc:
            if exc.errno == errno.ENOENT:
                raise Unavailable("%s is absent" % args.device) from exc
            raise Failure("open(%s) failed errno=%s (%s)"
                          % (args.device, errno.errorcode.get(exc.errno, exc.errno), exc.strerror)) from exc
        api = ioctl(kvm, KVM_GET_API_VERSION, 0, "KVM_GET_API_VERSION")
        if api != KVM_API_VERSION:
            raise Failure("KVM_GET_API_VERSION=%d, expected %d" % (api, KVM_API_VERSION))
        for cap, label in ((KVM_CAP_USER_MEMORY, "KVM_CAP_USER_MEMORY"),
                           (KVM_CAP_ARM_PSCI_0_2, "KVM_CAP_ARM_PSCI_0_2")):
            if ioctl(kvm, KVM_CHECK_EXTENSION, cap, "KVM_CHECK_EXTENSION(%s)" % label) <= 0:
                raise Failure("KVM does not report %s" % label)
        run_size = ioctl(kvm, KVM_GET_VCPU_MMAP_SIZE, 0, "KVM_GET_VCPU_MMAP_SIZE")
        if run_size < mmap.PAGESIZE:
            raise Failure("KVM_GET_VCPU_MMAP_SIZE=%d is smaller than one page" % run_size)

        vm = ioctl(kvm, KVM_CREATE_VM, 0, "KVM_CREATE_VM")
        ram = mmap.mmap(-1, RAM_SIZE, flags=mmap.MAP_PRIVATE | mmap.MAP_ANONYMOUS,
                        prot=mmap.PROT_READ | mmap.PROT_WRITE)
        code = struct.pack("<%dI" % len(GUEST_CODE), *GUEST_CODE)
        ram[0:len(code)] = code
        ram_address = ctypes.addressof(ctypes.c_char.from_buffer(ram))
        ioctl(vm, KVM_SET_USER_MEMORY_REGION,
              MEMORY_REGION.pack(0, 0, RAM_BASE, RAM_SIZE, ram_address),
              "KVM_SET_USER_MEMORY_REGION")

        vcpu = ioctl(vm, KVM_CREATE_VCPU, 0, "KVM_CREATE_VCPU")
        init = bytearray(VCPU_INIT.size)
        ioctl(vm, KVM_ARM_PREFERRED_TARGET, init, "KVM_ARM_PREFERRED_TARGET")
        target = VCPU_INIT.unpack(init)[0]
        ioctl(vcpu, KVM_ARM_VCPU_INIT,
              VCPU_INIT.pack(target, 1 << KVM_ARM_VCPU_PSCI_0_2, 0, 0, 0, 0, 0, 0),
              "KVM_ARM_VCPU_INIT(PSCI_0_2)")
        one_reg(vcpu, KVM_SET_ONE_REG, REG_PC, RAM_BASE)
        run = mmap.mmap(vcpu, run_size, flags=mmap.MAP_SHARED,
                        prot=mmap.PROT_READ | mmap.PROT_WRITE)
        print("kvm: api=%d vcpu_mmap=%d target=%d ram=0x%x+0x%x mmio=0x%x"
              % (api, run_size, target, RAM_BASE, RAM_SIZE, MMIO_BASE))

        signal.signal(signal.SIGALRM, expire)
        signal.alarm(args.timeout)
        expect_mmio(vcpu, run, 1, MMIO_BASE, True, data=WRITE_PATTERN)
        expect_mmio(vcpu, run, 2, MMIO_BASE + 4, False, reply=READ_COOKIE)
        expect_mmio(vcpu, run, 3, MMIO_BASE + 8, True, data=READ_COOKIE)
        reason, name = run_once(vcpu, run, 4)
        signal.alarm(0)
        if reason != KVM_EXIT_SYSTEM_EVENT:
            raise Failure("exit 4 is %s, expected SYSTEM_EVENT from PSCI SYSTEM_OFF" % name)
        event = struct.unpack_from("<I", run, RUN_EVENT_TYPE)[0]
        print("exit 4 SYSTEM_EVENT type=%d" % event)
        if event != KVM_SYSTEM_EVENT_SHUTDOWN:
            raise Failure("exit 4 SYSTEM_EVENT type=%d, expected SHUTDOWN=%d"
                          % (event, KVM_SYSTEM_EVENT_SHUTDOWN))
        pc = one_reg(vcpu, KVM_GET_ONE_REG, REG_PC)
        x4 = one_reg(vcpu, KVM_GET_ONE_REG, REG_X4)
        print("vcpu pc=0x%x x4=0x%x" % (pc, x4))
        if pc != RAM_BASE + HVC_OFFSET + 4:
            raise Failure("vCPU PC=0x%x after SYSTEM_OFF, expected 0x%x after the HVC"
                          % (pc, RAM_BASE + HVC_OFFSET + 4))
        if x4 != READ_COOKIE:
            raise Failure("guest x4=0x%x, expected the MMIO read cookie 0x%08x copied from w3"
                          % (x4, READ_COOKIE))
    except Expired:
        print("kvm-vcpu-exit: FAIL the guest did not reach its final exit within %d s"
              % args.timeout)
        return FAIL
    except Unavailable as exc:
        print("kvm-vcpu-exit: SKIP %s" % exc)
        return SKIP
    except Failure as exc:
        print("kvm-vcpu-exit: FAIL %s" % exc)
        return FAIL
    finally:
        signal.alarm(0)
    print("kvm-vcpu-exit: PASS")
    return PASS


if __name__ == "__main__":
    sys.stdout.reconfigure(line_buffering=True)
    sys.exit(main())
