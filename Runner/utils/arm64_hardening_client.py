#!/usr/bin/env python3
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
"""Exercise arm64 atomics, pointer authentication and BTI from user space.

Images ship no compiler, so this client carries small AArch64 routines as
instruction words, writes them to a fresh file under --workdir and maps that
file executable (PROT_BTI added for guarded mappings), which makes the kernel
synchronise the instruction cache for the new page. The routines are called
through ctypes:

  probe                    print the hwcaps and the pointer authentication
                           level, exit 0 when the routines can run
  elfnote PATH...          print the GNU property BTI and PAC markings of ELF
                           files
  cpu-features             read the EL0 ID register view with MRS on every
                           CPU and check it against the HWCAPs, /proc/cpuinfo,
                           sysfs identification registers, SVE/SME vector
                           instructions, PACIA without PAuth and a default
                           KVM vCPU, printing a "check <name> <status>" line
                           per assertion
  atomic-init FILE         create a zeroed shared counter page
  atomic-worker            increment the shared counter N times with LSE
                           LDADDAL, LSE CASAL, LL/SC LDAXR/STLXR or the kernel
                           FUTEX_WAKE_OP add, with --workers again until that
                           many workers started, print the increments done and
                           the sums of the values they read
  atomic-verify            check the counter total and, for read-returning
                           operations, that every increment read a distinct
                           previous value
  atomic-kpi               time an atomic operation with N overlapping workers
  pac-worker               sign, authenticate and strip pointers on every CPU,
                           check fork inheritance and PR_PAC_RESET_KEYS, and
                           expect a forged pointer and a corrupted signed
                           return address to trap in child processes
  pac-kpi                  time PAC instructions and pac-ret calls
  bti-worker               map guarded pages, check the "bt" VmFlag, call a
                           landing pad and expect an indirect call to a
                           non-landing-pad instruction to trap, on every CPU
  bti-kpi                  time indirect calls into guarded and unguarded pages

Trap children install a handler that exits with 16 * signal + si_code, so an
expected trap leaves no core dump or unhandled-signal kernel report. Checks
whose instructions must not trap run in such a child too, so a wrong trap is
reported by name instead of killing the worker. Workers started with --go
print "ready" and wait for that file before the measured work, so a caller
can start them together, and --seconds keeps them repeating that work for at
least that long. The atomic counters are 64-bit.

Errors are printed to stderr with "arm64_hardening_client:" and exit 1. Check
failures are printed as "FAIL: ..." lines and exit 1.
"""

import argparse
import ctypes
import mmap
import os
import resource
import select
import signal
import struct
import sys
import time

# AArch64 routines, assembled with GNU as (.arch armv8.5-a+pauth+lse) and kept
# as instruction words with their disassembly. Every routine that ctypes calls
# starts with "bti c", the landing pad for its BLR. Branch offsets are relative,
# so each routine runs from any address.
ROUTINES = {
    "ret42": (
        0xd503245f,  # bti c
        0x52800540,  # mov w0, #0x2a
        0xd65f03c0,  # ret
    ),
    "nolanding42": (
        0x52800540,  # mov w0, #0x2a
        0xd65f03c0,  # ret
    ),
    "atomic_ldadd": (
        0xd503245f,  # bti c
        0xd2800024,  # mov x4, #0x1
        0xd2800006,  # mov x6, #0x0
        0xd2800007,  # mov x7, #0x0
        0xf8e40003,  # ldaddal x4, x3, [x0]
        0x8b0300c6,  # add x6, x6, x3
        0x9b031c67,  # madd x7, x3, x3, x7
        0xf1000421,  # subs x1, x1, #0x1
        0x54ffff81,  # b.ne .-16
        0xa9001c46,  # stp x6, x7, [x2]
        0xd2800000,  # mov x0, #0x0
        0xd65f03c0,  # ret
    ),
    "atomic_cas": (
        0xd503245f,  # bti c
        0xd2800006,  # mov x6, #0x0
        0xd2800007,  # mov x7, #0x0
        0xf9400003,  # ldr x3, [x0]
        0x91000464,  # add x4, x3, #0x1
        0xaa0303e5,  # mov x5, x3
        0xc8e5fc04,  # casal x5, x4, [x0]
        0xeb0300bf,  # cmp x5, x3
        0xaa0503e3,  # mov x3, x5
        0x54ffff61,  # b.ne .-20
        0x8b0500c6,  # add x6, x6, x5
        0x9b051ca7,  # madd x7, x5, x5, x7
        0xaa0403e3,  # mov x3, x4
        0xf1000421,  # subs x1, x1, #0x1
        0x54fffec1,  # b.ne .-40
        0xa9001c46,  # stp x6, x7, [x2]
        0xd2800000,  # mov x0, #0x0
        0xd65f03c0,  # ret
    ),
    "atomic_llsc": (
        0xd503245f,  # bti c
        0xd2800006,  # mov x6, #0x0
        0xd2800007,  # mov x7, #0x0
        0xc85ffc03,  # ldaxr x3, [x0]
        0x91000464,  # add x4, x3, #0x1
        0xc805fc04,  # stlxr w5, x4, [x0]
        0x35ffffa5,  # cbnz w5, .-12
        0x8b0300c6,  # add x6, x6, x3
        0x9b031c67,  # madd x7, x3, x3, x7
        0xf1000421,  # subs x1, x1, #0x1
        0x54ffff21,  # b.ne .-28
        0xa9001c46,  # stp x6, x7, [x2]
        0xd2800000,  # mov x0, #0x0
        0xd65f03c0,  # ret
    ),
    "atomic_futex": (
        0xd503245f,  # bti c
        0xaa0003e9,  # mov x9, x0
        0xaa0103ea,  # mov x10, x1
        0xaa0203eb,  # mov x11, x2
        0xd282000c,  # mov x12, #0x1000
        0xf2a2000c,  # movk x12, #0x1000, lsl #16
        0xd280000d,  # mov x13, #0x0
        0xaa0b03e0,  # mov x0, x11
        0xd28010a1,  # mov x1, #0x85
        0xd2800002,  # mov x2, #0x0
        0xd2800003,  # mov x3, #0x0
        0xaa0903e4,  # mov x4, x9
        0xaa0c03e5,  # mov x5, x12
        0xd2800c48,  # mov x8, #0x62
        0xd4000001,  # svc #0x0
        0xd37ffc0e,  # lsr x14, x0, #63
        0x8b0e01ad,  # add x13, x13, x14
        0xf100054a,  # subs x10, x10, #0x1
        0x54fffea1,  # b.ne .-44
        0xaa0d03e0,  # mov x0, x13
        0xd65f03c0,  # ret
    ),
    "pac_sign": (
        0xd503245f,  # bti c
        0xdac10020,  # pacia x0, x1
        0xd65f03c0,  # ret
    ),
    "pac_auth": (
        0xd503245f,  # bti c
        0xdac11020,  # autia x0, x1
        0xd65f03c0,  # ret
    ),
    "pac_auth_load": (
        0xd503245f,  # bti c
        0xdac11020,  # autia x0, x1
        0xf9400000,  # ldr x0, [x0]
        0xd65f03c0,  # ret
    ),
    "pac_strip": (
        0xd503245f,  # bti c
        0xdac143e0,  # xpaci x0
        0xd65f03c0,  # ret
    ),
    "pac_generic": (
        0xd503245f,  # bti c
        0x9ac13000,  # pacga x0, x0, x1
        0xd65f03c0,  # ret
    ),
    "pac_ret_ok": (
        0xd503245f,  # bti c
        0xd503233f,  # paciasp
        0xd50323bf,  # autiasp
        0xd2800020,  # mov x0, #0x1
        0xd65f03c0,  # ret
    ),
    "pac_ret_corrupt": (
        0xd503245f,  # bti c
        0xd503233f,  # paciasp
        0xd24b03de,  # eor x30, x30, #0x20000000000000
        0xd50323bf,  # autiasp
        0xd2800020,  # mov x0, #0x1
        0xd65f03c0,  # ret
    ),
    "kpi_pac": (
        0xd503245f,  # bti c
        0xd2820002,  # mov x2, #0x1000
        0xd2800aa3,  # mov x3, #0x55
        0xdac10062,  # pacia x2, x3
        0xdac11062,  # autia x2, x3
        0xf1000400,  # subs x0, x0, #0x1
        0x54ffffa1,  # b.ne .-12
        0xaa0203e0,  # mov x0, x2
        0xd65f03c0,  # ret
    ),
    "kpi_nop": (
        0xd503245f,  # bti c
        0xd2820002,  # mov x2, #0x1000
        0xd503201f,  # nop
        0xd503201f,  # nop
        0xf1000400,  # subs x0, x0, #0x1
        0x54ffffa1,  # b.ne .-12
        0xaa0203e0,  # mov x0, x2
        0xd65f03c0,  # ret
    ),
    "kpi_pacret_call": (
        0xd503245f,  # bti c
        0xaa1e03e9,  # mov x9, x30
        0x94000005,  # bl .+20
        0xf1000400,  # subs x0, x0, #0x1
        0x54ffffc1,  # b.ne .-8
        0xaa0903fe,  # mov x30, x9
        0xd65f03c0,  # ret
        0xd503233f,  # paciasp
        0xd50323bf,  # autiasp
        0xd65f03c0,  # ret
    ),
    "kpi_plain_call": (
        0xd503245f,  # bti c
        0xaa1e03e9,  # mov x9, x30
        0x94000005,  # bl .+20
        0xf1000400,  # subs x0, x0, #0x1
        0x54ffffc1,  # b.ne .-8
        0xaa0903fe,  # mov x30, x9
        0xd65f03c0,  # ret
        0xd503201f,  # nop
        0xd503201f,  # nop
        0xd65f03c0,  # ret
    ),
    "kpi_indirect": (
        0xd503245f,  # bti c
        0xaa1e03e9,  # mov x9, x30
        0xd63f0020,  # blr x1
        0xf1000400,  # subs x0, x0, #0x1
        0x54ffffc1,  # b.ne .-8
        0xaa0903fe,  # mov x30, x9
        0xd65f03c0,  # ret
    ),
    "leaf_bti": (
        0xd503245f,  # bti c
        0xd65f03c0,  # ret
    ),
    "sig_handler": (
        0xd503245f,  # bti c
        0xb9400822,  # ldr w2, [x1, #8]
        0x531c6c00,  # lsl w0, w0, #4
        0x0b020000,  # add w0, w0, w2
        0xd2800bc8,  # mov x8, #0x5e
        0xd4000001,  # svc #0x0
        0x14000000,  # b .-24
    ),
    "pac_reset_child": (
        0xd503245f,  # bti c
        0xaa0003e9,  # mov x9, x0
        0xaa0103ea,  # mov x10, x1
        0xaa0203eb,  # mov x11, x2
        0xd280000c,  # mov x12, #0x0
        0xf86c7943,  # ldr x3, [x10, x12, lsl #3]
        0xf86c7964,  # ldr x4, [x11, x12, lsl #3]
        0xdac10083,  # pacia x3, x4
        0x9100218d,  # add x13, x12, #0x8
        0xf82d7923,  # str x3, [x9, x13, lsl #3]
        0x9100058c,  # add x12, x12, #0x1
        0xf100219f,  # cmp x12, #0x8
        0x54ffff21,  # b.ne .-28
        0xd28006c0,  # mov x0, #0x36
        0xd2800001,  # mov x1, #0x0
        0xd2800002,  # mov x2, #0x0
        0xd2800003,  # mov x3, #0x0
        0xd2800004,  # mov x4, #0x0
        0xd28014e8,  # mov x8, #0xa7
        0xd4000001,  # svc #0x0
        0xf9004120,  # str x0, [x9, #128]
        0xd280000c,  # mov x12, #0x0
        0xf86c7943,  # ldr x3, [x10, x12, lsl #3]
        0xf86c7964,  # ldr x4, [x11, x12, lsl #3]
        0xdac10083,  # pacia x3, x4
        0xf82c7923,  # str x3, [x9, x12, lsl #3]
        0x9100058c,  # add x12, x12, #0x1
        0xf100219f,  # cmp x12, #0x8
        0x54ffff41,  # b.ne .-24
        0xd2800000,  # mov x0, #0x0
        0xd2800bc8,  # mov x8, #0x5e
        0xd4000001,  # svc #0x0
        0x17fffff6,  # b .-40
    ),
    "read_isar1": (
        0xd503245f,  # bti c
        0xd5380620,  # mrs x0, id_aa64isar1_el1
        0xd65f03c0,  # ret
    ),
    "read_isar2": (
        0xd503245f,  # bti c
        0xd5380640,  # mrs x0, id_aa64isar2_el1
        0xd65f03c0,  # ret
    ),
    "sve_rdvl": (
        0xd503245f,  # bti c
        0x04bf5020,  # rdvl x0, #1
        0xd65f03c0,  # ret
    ),
    "sme_rdsvl": (
        0xd503245f,  # bti c
        0x04bf5820,  # rdsvl x0, #1
        0xd65f03c0,  # ret
    ),
}

# Registers of the ID space (op0 3, op1 0, CRn 0) that the kernel emulates
# for EL0, see Documentation/arch/arm64/cpu-feature-registers.rst, as (name,
# CRm, op2). "mrs x0, <register>" is 0xd5380000 | CRm << 8 | op2 << 5, the
# words GNU as emits for these names. Each gets a routine mrs_<name>.
ID_REGISTERS = (
    ("MIDR_EL1", 0, 0),
    ("MPIDR_EL1", 0, 5),
    ("REVIDR_EL1", 0, 6),
    ("ID_AA64PFR0_EL1", 4, 0),
    ("ID_AA64PFR1_EL1", 4, 1),
    ("ID_AA64ZFR0_EL1", 4, 4),
    ("ID_AA64SMFR0_EL1", 4, 5),
    ("ID_AA64DFR0_EL1", 5, 0),
    ("ID_AA64ISAR0_EL1", 6, 0),
    ("ID_AA64ISAR1_EL1", 6, 1),
    ("ID_AA64ISAR2_EL1", 6, 2),
    ("ID_AA64MMFR0_EL1", 7, 0),
    ("ID_AA64MMFR1_EL1", 7, 1),
    ("ID_AA64MMFR2_EL1", 7, 2),
)
for _name, _crm, _op2 in ID_REGISTERS:
    ROUTINES["mrs_" + _name.lower()] = (
        0xd503245f,  # bti c
        0xd5380000 | _crm << 8 | _op2 << 5,  # mrs x0, <register>
        0xd65f03c0,  # ret
    )

# Routine contracts (AAPCS64 arguments x0, x1, x2, result x0):
#   ret42, nolanding42()                  -> 42, nolanding42 has no landing pad
#   atomic_ldadd|cas|llsc(addr, n, out)   n increments of the u64 at addr,
#                                         out[0] sum and out[1] sum of squares
#                                         of the values read, -> 0
#   atomic_futex(addr, n, word)           n FUTEX_WAKE_OP calls whose operation
#                                         adds 1 to the u32 at addr, the low
#                                         half of the u64 counter, -> number
#                                         of calls that failed
#   pac_sign|pac_auth(ptr, mod)           PACIA or AUTIA with the IA key
#   pac_auth_load(ptr, mod)               AUTIA, then load from the result
#   pac_strip(ptr)                        XPACI
#   pac_generic(value, mod)               PACGA with the GA key
#   pac_ret_ok, pac_ret_corrupt()         sign the return address, flip PAC
#                                         bit 53 (corrupt only), authenticate
#                                         and return, -> 1
#   pac_reset_child(out, ptrs, mods)      sign 8 pairs into out[8..15], call
#                                         prctl(PR_PAC_RESET_KEYS, 0) into
#                                         out[16], sign again into out[0..7]
#                                         and exit_group(0) without returning
#                                         through frames signed with old keys
#   kpi_pac|kpi_nop(n)                    n dependent PACIA+AUTIA pairs or
#                                         NOP pairs
#   kpi_pacret_call|kpi_plain_call(n)     n BL calls of a leaf with or without
#                                         PACIASP/AUTIASP
#   kpi_indirect(n, target)               n BLR calls of target
#   leaf_bti()                            landing pad and RET
#   sig_handler(sig, info, ctx)           exit_group(16 * sig + si_code)
#   read_isar1(), read_isar2()            MRS ID_AA64ISAR1_EL1 or
#                                         ID_AA64ISAR2_EL1, emulated by the
#                                         kernel for EL0
#   mrs_<register>()                      MRS of one ID_REGISTERS entry
#   sve_rdvl(), sme_rdsvl()               the SVE or streaming SVE vector
#                                         length in bytes, SIGILL without
#                                         SVE or SME

PROT_READ = 0x1
PROT_WRITE = 0x2
PROT_EXEC = 0x4
PROT_BTI = 0x10
MAP_SHARED = 0x01
MAP_PRIVATE = 0x02
AT_HWCAP = 16
AT_HWCAP2 = 26
HWCAP_ATOMICS = 1 << 8
HWCAP_CPUID = 1 << 11
HWCAP_PACA = 1 << 30
HWCAP_PACG = 1 << 31
HWCAP2_BTI = 1 << 17
SA_SIGINFO = 0x4
SIGILL = 4
SIGBUS = 7
SIGSEGV = 11
PAGE = 4096
COUNTER_BYTES = 65536
SLOT_BYTES = 128
ARRIVE_SLOT = COUNTER_BYTES // SLOT_BYTES - 1

# Exit status of a trap child: 16 * signal + si_code from sig_handler, 0 when
# the call returned (the expected value, when one was given), 3 when the
# child could not run the call, WRONG_VALUE when it returned another value.
WRONG_VALUE = 4
TRAP_NAMES = {
    16 * SIGILL + 1: "SIGILL/ILL_ILLOPC",
    16 * SIGILL + 2: "SIGILL/ILL_ILLOPN",
    16 * SIGSEGV + 1: "SIGSEGV/SEGV_MAPERR",
    16 * SIGSEGV + 2: "SIGSEGV/SEGV_ACCERR",
    16 * SIGBUS + 1: "SIGBUS/BUS_ADRALN",
}

LIBC = ctypes.CDLL(None, use_errno=True)
LIBC.mmap.restype = ctypes.c_void_p
LIBC.mmap.argtypes = [ctypes.c_void_p, ctypes.c_size_t, ctypes.c_int,
                      ctypes.c_int, ctypes.c_int, ctypes.c_long]
LIBC.getauxval.restype = ctypes.c_ulong
LIBC.getauxval.argtypes = [ctypes.c_ulong]
LIBC.sched_getcpu.restype = ctypes.c_int
LIBC.sched_getcpu.argtypes = []
LIBC.prctl.restype = ctypes.c_int
LIBC.prctl.argtypes = [ctypes.c_int, ctypes.c_ulong, ctypes.c_ulong,
                       ctypes.c_ulong, ctypes.c_ulong]
LIBC.ioctl.restype = ctypes.c_int
LIBC.ioctl.argtypes = [ctypes.c_int, ctypes.c_ulong, ctypes.c_void_p]
MAP_FAILED = ctypes.c_void_p(-1).value

U64 = ctypes.c_uint64
FN_U64_U64_U64 = ctypes.CFUNCTYPE(U64, U64, U64)
FN_U64_U64 = ctypes.CFUNCTYPE(U64, U64)
FN_U64 = ctypes.CFUNCTYPE(U64)
FN_U64_3 = ctypes.CFUNCTYPE(U64, U64, U64, U64)


class Sigaction(ctypes.Structure):
    """struct sigaction of the arm64 glibc ABI."""
    _fields_ = [("handler", ctypes.c_void_p),
                ("mask", ctypes.c_ubyte * 128),
                ("flags", ctypes.c_int),
                ("restorer", ctypes.c_void_p)]


LIBC.sigaction.argtypes = [ctypes.c_int, ctypes.POINTER(Sigaction),
                           ctypes.POINTER(Sigaction)]


class ClientError(Exception):
    """A setup step failed, the message names the operation and errno."""


def fail_errno(what):
    err = ctypes.get_errno()
    return ClientError("%s: %s (errno %d)" % (what, os.strerror(err), err))


class Code:
    """The routines mapped from a fresh file, unguarded and optionally guarded."""

    def __init__(self, workdir, guarded=False):
        words = []
        self.offsets = {}
        for name, body in ROUTINES.items():
            self.offsets[name] = 4 * len(words)
            words.extend(body)
        blob = struct.pack("<%dI" % len(words), *words)
        self.size = (len(blob) + PAGE - 1) // PAGE * PAGE
        path = os.path.join(workdir, "arm64-code-%d-%d.bin" % (os.getpid(), time.monotonic_ns()))
        try:
            fd = os.open(path, os.O_RDWR | os.O_CREAT | os.O_EXCL, 0o600)
        except OSError as exc:
            raise ClientError("cannot create %s: %s" % (path, exc.strerror)) from exc
        try:
            os.write(fd, blob + b"\0" * (self.size - len(blob)))
            self.base = self._map(fd, PROT_READ | PROT_EXEC, path)
            self.guarded = self._map(fd, PROT_READ | PROT_EXEC | PROT_BTI, path) if guarded else None
        finally:
            os.close(fd)
            os.unlink(path)

    def _map(self, fd, prot, path):
        addr = LIBC.mmap(None, self.size, prot, MAP_PRIVATE, fd, 0)
        if addr in (None, MAP_FAILED):
            raise fail_errno("mmap of %s with prot 0x%x" % (path, prot))
        return addr

    def addr(self, name, guarded=False):
        return (self.guarded if guarded else self.base) + self.offsets[name]

    def fn(self, proto, name, guarded=False):
        return proto(self.addr(name, guarded))


def hwcaps():
    return LIBC.getauxval(AT_HWCAP), LIBC.getauxval(AT_HWCAP2)


def pin(cpu):
    """Run on one CPU and return the CPU the kernel reports afterwards."""
    if cpu is not None:
        os.sched_setaffinity(0, {cpu})
    return LIBC.sched_getcpu()


def go_barrier(path, timeout):
    """Print ready, then wait until the start file exists."""
    if not path:
        return
    print("ready", flush=True)
    deadline = time.monotonic() + timeout
    while not os.path.exists(path):
        if time.monotonic() > deadline:
            raise ClientError("start file %s did not appear within %ss" % (path, timeout))
        time.sleep(0.0005)


def install_trap_handlers(code):
    action = Sigaction()
    action.handler = code.addr("sig_handler")
    action.flags = SA_SIGINFO
    for sig in (SIGILL, SIGSEGV, SIGBUS):
        if LIBC.sigaction(sig, ctypes.byref(action), None) != 0:
            raise fail_errno("sigaction %d" % sig)


def run_trap_child(code, call, cpu, expect=None):
    """Run call() in a child on cpu, return its exit status (see TRAP_NAMES).

    With expect, a call that returns another value exits WRONG_VALUE, so a
    check whose instructions may trap runs without killing the caller."""
    sys.stdout.flush()
    sys.stderr.flush()
    pid = os.fork()
    if pid == 0:
        status = 3
        try:
            resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
            pin(cpu)
            install_trap_handlers(code)
            result = call()
            status = 0 if expect is None or result == expect else WRONG_VALUE
            sys.stdout.flush()
        except BaseException:  # pylint: disable=broad-except
            status = 3
        os._exit(status)
    _, wstatus = os.waitpid(pid, 0)
    if os.WIFEXITED(wstatus):
        return os.WEXITSTATUS(wstatus)
    return 1000 + os.WTERMSIG(wstatus)


def trap_name(status):
    if status == 0:
        return "returned normally"
    if status == 3:
        return "child setup failed"
    if status == WRONG_VALUE:
        return "returned a wrong value"
    if status >= 1000:
        return "killed by signal %d" % (status - 1000)
    return TRAP_NAMES.get(status, "exit status %d" % status)


def cpu_list(text):
    cpus = []
    for part in text.replace(" ", ",").replace("\n", ",").split(","):
        part = part.strip()
        if not part:
            continue
        if "-" in part:
            low, high = part.split("-", 1)
            cpus.extend(range(int(low), int(high) + 1))
        else:
            cpus.append(int(part))
    if not cpus:
        raise ClientError("empty CPU list '%s'" % text)
    return cpus


def stats(values):
    ordered = sorted(values)
    count = len(ordered)
    mid = count // 2
    median = ordered[mid] if count % 2 else (ordered[mid - 1] + ordered[mid]) / 2.0
    return median, ordered[0], ordered[-1]


# --------------------------------------------------------------- probe, elf

def pauth_level(isar1, isar2):
    """Return the address authentication level and the ID register field it
    came from: the highest of ID_AA64ISAR1_EL1.APA (bits 7:4, QARMA5),
    ID_AA64ISAR1_EL1.API (bits 11:8, IMPLEMENTATION DEFINED) and
    ID_AA64ISAR2_EL1.APA3 (bits 15:12, QARMA3). The levels are the same in
    every field: 1 PAuth, 2 EPAC, 3 PAuth2, 4 FPAC, 5 FPACCOMBINE."""
    fields = (("ID_AA64ISAR1_EL1.APA", (isar1 >> 4) & 0xF),
              ("ID_AA64ISAR1_EL1.API", (isar1 >> 8) & 0xF),
              ("ID_AA64ISAR2_EL1.APA3", (isar2 >> 12) & 0xF))
    name, level = max(fields, key=lambda item: item[1])
    return level, (name if level else "none")


def cmd_probe(args):
    cap, cap2 = hwcaps()
    level = "unknown"
    field = "unknown"
    code = Code(args.workdir)
    if code.fn(FN_U64, "ret42")() != 42:
        raise ClientError("the mapped test routine did not return 42")
    if cap & HWCAP_CPUID:
        value, field = pauth_level(code.fn(FN_U64, "read_isar1")(), code.fn(FN_U64, "read_isar2")())
        level = str(value)
    print("hwcap atomics=%d paca=%d pacg=%d bti=%d cpuid=%d pauth_level=%s pauth_field=%s" % (
        bool(cap & HWCAP_ATOMICS), bool(cap & HWCAP_PACA), bool(cap & HWCAP_PACG),
        bool(cap2 & HWCAP2_BTI), bool(cap & HWCAP_CPUID), level, field))
    print("native ok")
    return 0


def elf_features(path):
    """Return (bti, pac) from the GNU_PROPERTY_AARCH64_FEATURE_1_AND property."""
    with open(path, "rb") as handle:
        data = handle.read()
    if data[:4] != b"\x7fELF" or data[4] != 2 or data[5] != 1:
        raise ClientError("%s is not a little-endian ELF64 file" % path)
    phoff, = struct.unpack_from("<Q", data, 32)
    phentsize, phnum = struct.unpack_from("<HH", data, 54)
    segments = []
    for i in range(phnum):
        entry = phoff + i * phentsize
        p_type, = struct.unpack_from("<I", data, entry)
        p_offset, = struct.unpack_from("<Q", data, entry + 8)
        p_filesz, = struct.unpack_from("<Q", data, entry + 32)
        p_align, = struct.unpack_from("<Q", data, entry + 48)
        # PT_GNU_PROPERTY first, PT_NOTE for linkers that do not emit it.
        if p_type == 0x6474e553:
            segments.insert(0, (p_offset, p_filesz, 8))
        elif p_type == 4:
            segments.append((p_offset, p_filesz, 8 if p_align == 8 else 4))
    for offset, size, align in segments:
        pos, end = offset, offset + size
        while pos + 12 <= end:
            namesz, descsz, ntype = struct.unpack_from("<III", data, pos)
            desc = pos + 12 + (namesz + align - 1) // align * align
            if ntype == 5 and data[pos + 12:pos + 12 + namesz].rstrip(b"\0") == b"GNU":
                ppos = desc
                while ppos + 8 <= desc + descsz:
                    pr_type, pr_size = struct.unpack_from("<II", data, ppos)
                    if pr_type == 0xC0000000 and pr_size >= 4:
                        features, = struct.unpack_from("<I", data, ppos + 8)
                        return features & 1, (features >> 1) & 1
                    ppos += 8 + (pr_size + 7) // 8 * 8
            pos = desc + (descsz + align - 1) // align * align
    return 0, 0


def cmd_elfnote(args):
    status = 0
    for path in args.paths:
        real = os.path.realpath(path)
        try:
            bti, pac = elf_features(real)
        except (OSError, ClientError, struct.error) as exc:
            print("arm64_hardening_client: %s: %s" % (path, exc), file=sys.stderr)
            status = 1
            continue
        print("%s %s bti=%d pac=%d" % (path, real, bti, pac))
    return status


# --------------------------------------------------------------- atomics

READ_OPS = ("ldadd", "cas", "llsc")
OPS = READ_OPS + ("futex",)


def map_counter(path):
    fd = os.open(path, os.O_RDWR)
    try:
        area = mmap.mmap(fd, COUNTER_BYTES, mmap.MAP_SHARED, mmap.PROT_READ | mmap.PROT_WRITE)
    finally:
        os.close(fd)
    return area, ctypes.addressof(ctypes.c_char.from_buffer(area))


def atomic_call(code, op, addr, iterations, out, word):
    if op == "futex":
        return code.fn(FN_U64_3, "atomic_futex")(addr, iterations, ctypes.addressof(word))
    return code.fn(FN_U64_3, "atomic_" + op)(addr, iterations, ctypes.addressof(out))


def cmd_atomic_init(args):
    with open(args.counter, "wb") as handle:
        handle.write(b"\0" * COUNTER_BYTES)
    return 0


def cmd_atomic_worker(args):
    code = Code(args.workdir)
    area, base = map_counter(args.counter)
    out = (U64 * 2)()
    word = ctypes.c_uint32(0)
    mask = (1 << 64) - 1
    if not 0 <= args.slot < ARRIVE_SLOT:
        raise ClientError("slot must be 0 to %d, slot %d holds the start count" % (ARRIVE_SLOT - 1, ARRIVE_SLOT))
    home = pin(args.cpu)
    go_barrier(args.go, args.go_timeout)
    start = time.monotonic_ns()
    busy_until = time.monotonic() + args.seconds
    status = 0
    if args.workers:
        # Count this worker as started, then repeat the batch until every
        # worker has started, so all of them increment at the same time.
        code.fn(FN_U64_3, "atomic_llsc")(base + ARRIVE_SLOT * SLOT_BYTES, 1, ctypes.addressof(out))
    deadline = time.monotonic() + args.go_timeout
    done = errors = total = squares = 0
    while True:
        errors += atomic_call(code, args.op, base + args.slot * SLOT_BYTES, args.iterations, out, word)
        done += args.iterations
        if args.op != "futex":
            total = (total + out[0]) & mask
            squares = (squares + out[1]) & mask
        started = args.workers
        if args.workers:
            started = struct.unpack_from("<Q", area, ARRIVE_SLOT * SLOT_BYTES)[0]
        if started >= args.workers:
            # --seconds keeps every worker incrementing for that long.
            if errors or time.monotonic() >= busy_until:
                break
            continue
        if time.monotonic() > deadline:
            print("FAIL: only %d of %d workers started within %ss" % (started, args.workers, args.go_timeout))
            status = 1
            break
    end = time.monotonic_ns()
    end_cpu = LIBC.sched_getcpu()
    print("worker op=%s cpu=%d cpu_end=%d iterations=%d sum=%d sumsq=%d errors=%d start_ns=%d end_ns=%d" % (
        args.op, home, end_cpu, done, total, squares, errors, start, end))
    if args.cpu is not None and end_cpu != args.cpu:
        print("FAIL: worker pinned to CPU%d ran on CPU%d" % (args.cpu, end_cpu))
        status = 1
    if errors:
        print("FAIL: %d of %d FUTEX_WAKE_OP calls failed" % (errors, done))
        status = 1
    del area
    return status


def cmd_atomic_verify(args):
    area, _ = map_counter(args.counter)
    observed = struct.unpack_from("<Q", area, args.slot * SLOT_BYTES)[0]
    workers = []
    for log in args.logs:
        with open(log, "r", encoding="utf-8", errors="replace") as handle:
            for line in handle:
                if line.startswith("worker "):
                    workers.append(dict(item.split("=", 1) for item in line.split()[1:]))
    total = args.expect
    if total is None:
        total = sum(int(fields["iterations"]) for fields in workers)
    status = 0
    print("counter observed=%d expected=%d" % (observed, total))
    if any(fields.get("op") == "futex" for fields in workers):
        # FUTEX_WAKE_OP adds to the low 32-bit futex word without a carry
        # into the high half, so only the low 32 bits are exact.
        if observed & 0xFFFFFFFF != total & 0xFFFFFFFF:
            print("FAIL: the low 32 bits of the counter are %d after %d increments (%d modulo 2^32), increments were lost or duplicated" % (
                observed & 0xFFFFFFFF, total, total & 0xFFFFFFFF))
            status = 1
        else:
            print("counter exact modulo 2^32: FUTEX_WAKE_OP adds to the low 32-bit word of the counter")
    elif observed != total:
        print("FAIL: the counter is %d after %d increments, %d increments were lost or duplicated" % (
            observed, total, total - observed))
        status = 1
    sums = [0, 0]
    readers = 0
    for fields in workers:
        if fields.get("op") in READ_OPS:
            readers += 1
            sums[0] += int(fields["sum"])
            sums[1] += int(fields["sumsq"])
    if readers and readers == len(args.logs):
        mask = (1 << 64) - 1
        want_sum = (total * (total - 1) // 2) & mask
        want_sq = ((total - 1) * total * (2 * total - 1) // 6) & mask
        if (sums[0] & mask, sums[1] & mask) == (want_sum, want_sq):
            print("fetched values distinct: the %d increments read every value from 0 to %d once" % (total, total - 1))
        else:
            print("FAIL: the values read by the increments are not 0..%d each once (sum %d want %d, sum of squares %d want %d)" % (
                total - 1, sums[0] & mask, want_sum, sums[1] & mask, want_sq))
            status = 1
    elif readers:
        print("fetched values not checked: FUTEX_WAKE_OP increments do not return the value they read")
    del area
    return status


KPI_READY_SECONDS = 60


def cmd_atomic_kpi(args):
    code = Code(args.workdir)
    cpus = cpu_list(args.cpus)
    op = args.op
    private = op.endswith("-private")
    base_op = op[:-len("-private")] if private else op
    if base_op not in READ_OPS:
        raise ClientError("unsupported KPI operation %s" % op)
    if args.workers * SLOT_BYTES > COUNTER_BYTES:
        raise ClientError("at most %d workers" % (COUNTER_BYTES // SLOT_BYTES))
    area = mmap.mmap(-1, COUNTER_BYTES)
    base = ctypes.addressof(ctypes.c_char.from_buffer(area))
    results = []
    status = 0
    for sample in range(args.warmup + args.samples):
        area[:] = b"\0" * COUNTER_BYTES
        ready_r, ready_w = os.pipe()
        go_r, go_w = os.pipe()
        res_r, res_w = os.pipe()
        sys.stdout.flush()
        pids = []
        for i in range(args.workers):
            pid = os.fork()
            if pid == 0:
                rc = 3
                try:
                    os.close(go_w)
                    os.close(ready_r)
                    os.close(res_r)
                    try:
                        pin(cpus[i % len(cpus)])
                    except OSError:
                        # Report the failure instead of ready, so the
                        # parent does not wait for this worker.
                        os.write(ready_w, b"x")
                        raise
                    out = (U64 * 2)()
                    os.write(ready_w, b"r")
                    os.read(go_r, 1)
                    start = time.perf_counter_ns()
                    code.fn(FN_U64_3, "atomic_" + base_op)(
                        base + (i * SLOT_BYTES if private else 0), args.iterations, ctypes.addressof(out))
                    elapsed = time.perf_counter_ns() - start
                    os.write(res_w, struct.pack("<IQ", i, elapsed))
                    rc = 0
                except BaseException:  # pylint: disable=broad-except
                    rc = 3
                os._exit(rc)
            pids.append(pid)
        os.close(ready_w)
        os.close(go_r)
        os.close(res_w)
        got = b""
        deadline = time.monotonic() + KPI_READY_SECONDS
        while len(got) < args.workers and time.monotonic() < deadline:
            readable, _, _ = select.select([ready_r], [], [], 1.0)
            if readable:
                chunk = os.read(ready_r, args.workers - len(got))
                if not chunk:
                    break
                got += chunk
        if got != b"r" * args.workers:
            # Stop the workers before the release, so none of them runs a
            # sample that is not contended as requested.
            print("FAIL: only %d of %d KPI workers became ready within %ds in sample %d" % (
                got.count(b"r"), args.workers, KPI_READY_SECONDS, sample), flush=True)
            for pid in pids:
                os.kill(pid, signal.SIGKILL)
            for pid in pids:
                os.waitpid(pid, 0)
            for fd in (go_w, ready_r, res_r):
                os.close(fd)
            status = 1
            break
        os.close(go_w)
        elapsed = {}
        blob = b""
        while True:
            chunk = os.read(res_r, 4096)
            if not chunk:
                break
            blob += chunk
        for pos in range(0, len(blob) - len(blob) % 12, 12):
            idx, value = struct.unpack_from("<IQ", blob, pos)
            elapsed[idx] = value
        bad = 0
        for pid in pids:
            _, wstatus = os.waitpid(pid, 0)
            if not os.WIFEXITED(wstatus) or os.WEXITSTATUS(wstatus) != 0:
                bad += 1
        os.close(ready_r)
        os.close(res_r)
        if bad or len(elapsed) != args.workers:
            print("FAIL: %d of %d KPI workers failed in sample %d" % (max(bad, args.workers - len(elapsed)), args.workers, sample))
            status = 1
            break
        if private:
            counts = [struct.unpack_from("<Q", area, i * SLOT_BYTES)[0] for i in range(args.workers)]
            expect = [args.iterations] * args.workers
        else:
            counts = [struct.unpack_from("<Q", area, 0)[0]]
            expect = [args.iterations * args.workers]
        if counts != expect:
            print("FAIL: sample %d counted %s, expected %s" % (sample, counts, expect))
            status = 1
            break
        ns_per_op = sum(elapsed.values()) / len(elapsed) / args.iterations
        mops = args.workers * args.iterations / max(elapsed.values()) * 1000.0
        kind = "warmup" if sample < args.warmup else "sample"
        print("%s op=%s workers=%d ns_per_op=%.3f mops=%.3f" % (kind, op, args.workers, ns_per_op, mops))
        if kind == "sample":
            results.append((ns_per_op, mops))
    if results:
        med, low, high = stats([r[0] for r in results])
        mmed, mlow, mhigh = stats([r[1] for r in results])
        print("kpi op=%s workers=%d samples=%d iterations=%d ns_per_op_median=%.3f ns_per_op_min=%.3f ns_per_op_max=%.3f "
              "mops_median=%.3f mops_min=%.3f mops_max=%.3f" % (
                  op, args.workers, len(results), args.iterations, med, low, high, mmed, mlow, mhigh))
    del area
    return status


# --------------------------------------------------------------- PAC

PAC_PTRS = [0x0000001234567000 + i * 0x100000 for i in range(8)]
PAC_MODS = [0x1111 * (i + 1) for i in range(8)]


def pac_vectors(sign, generic):
    return ([sign(p, m) for p, m in zip(PAC_PTRS, PAC_MODS)],
            [generic(p, m) for p, m in zip(PAC_PTRS, PAC_MODS)])


class Failures(list):
    """Check failures, each printed as a FAIL line as soon as it is found, so
    the reason reaches the log even if a later step kills the worker. Only
    the first FAIL_LINES are printed."""

    def add(self, text):
        self.append(text)
        if len(self) <= FAIL_LINES:
            print("FAIL: " + text, flush=True)
        elif len(self) == FAIL_LINES + 1:
            print("FAIL: further failures are counted but not printed", flush=True)

    def summary(self):
        if len(self) > FAIL_LINES:
            print("FAIL: %d failures in total, the first %d are printed above" % (len(self), FAIL_LINES))


FAIL_LINES = 20


def cmd_pac_worker(args):
    cap, _ = hwcaps()
    if not cap & HWCAP_PACA:
        raise ClientError("the paca hwcap is not set, address authentication is unavailable to user space")
    code = Code(args.workdir)
    sign = code.fn(FN_U64_U64_U64, "pac_sign")
    auth = code.fn(FN_U64_U64_U64, "pac_auth")
    auth_load = code.fn(FN_U64_U64_U64, "pac_auth_load")
    strip = code.fn(FN_U64_U64, "pac_strip")
    generic = code.fn(FN_U64_U64_U64, "pac_generic") if cap & HWCAP_PACG else (lambda p, m: 0)
    cpus = cpu_list(args.cpus)
    home = pin(args.cpu)
    go_barrier(args.go, args.go_timeout)
    start = time.monotonic_ns()
    busy_until = time.monotonic() + args.seconds
    fails = Failures()
    signed, gen = pac_vectors(sign, generic)

    def auth_mismatches():
        """AUTIA the signed pointers, print and count the wrong results."""
        bad = 0
        for s, p, m in zip(signed, PAC_PTRS, PAC_MODS):
            got = auth(s, m)
            if got != p:
                bad += 1
                print("auth-mismatch cpu=%d signed=0x%x modifier=0x%x got=0x%x want=0x%x" % (
                    LIBC.sched_getcpu(), s, m, got, p))
        return bad

    # AUTIA traps on FPAC CPUs when the keys are wrong, so every AUT check
    # that must succeed runs in a child and a trap becomes a named status.
    if all(s == p for s, p in zip(signed, PAC_PTRS)):
        fails.add("PACIA returned all 8 pointers unchanged on CPU%d, the kernel did not enable the IA key for this task" % home)
    status = run_trap_child(code, auth_mismatches, home, expect=0)
    if status != 0:
        fails.add("AUTIA of the 8 pointers signed on CPU%d did not return them on CPU%d: %s" % (home, home, trap_name(status)))
    for s, p in zip(signed, PAC_PTRS):
        if strip(s) != p:
            fails.add("XPACI of 0x%x gave 0x%x, not 0x%x" % (s, strip(s), p))
    visited = passes = 0
    # --seconds keeps the migrations going for that long, until a failure.
    while passes < args.passes or (not fails and time.monotonic() < busy_until):
        passes += 1
        for cpu in cpus:
            now = pin(cpu)
            if now != cpu:
                fails.add("migration to CPU%d ran on CPU%d" % (cpu, now))
                continue
            visited += 1
            again, gen_again = pac_vectors(sign, generic)
            if again != signed:
                fails.add("the IA signatures on CPU%d differ from CPU%d, the task's keys are not restored on every CPU" % (cpu, home))
            if gen_again != gen:
                fails.add("the PACGA results on CPU%d differ from CPU%d" % (cpu, home))
            status = run_trap_child(code, auth_mismatches, cpu, expect=0)
            if status != 0:
                fails.add("AUTIA of the pointers signed on CPU%d failed on CPU%d: %s" % (home, cpu, trap_name(status)))
    pin(home)

    # Fork inheritance and key reset, in a child that never returns through
    # frames signed with the old keys.
    shared = mmap.mmap(-1, PAGE)
    out = ctypes.addressof(ctypes.c_char.from_buffer(shared))
    ptrs = (U64 * 8)(*PAC_PTRS)
    mods = (U64 * 8)(*PAC_MODS)
    sys.stdout.flush()
    pid = os.fork()
    if pid == 0:
        try:
            pin(home)
            code.fn(FN_U64_3, "pac_reset_child")(out, ctypes.addressof(ptrs), ctypes.addressof(mods))
        finally:
            os._exit(3)
    _, wstatus = os.waitpid(pid, 0)
    after = list(struct.unpack_from("<8Q", shared, 0))
    before = list(struct.unpack_from("<8Q", shared, 64))
    prctl_rc = struct.unpack_from("<q", shared, 128)[0]
    if not os.WIFEXITED(wstatus) or os.WEXITSTATUS(wstatus) != 0:
        fails.add("the key reset child did not exit cleanly (wait status 0x%x)" % wstatus)
    elif before != signed:
        fails.add("a forked child signs differently from its parent, fork did not inherit the keys")
    elif prctl_rc != 0:
        fails.add("prctl(PR_PAC_RESET_KEYS) failed with %d" % prctl_rc)
    elif after == before:
        fails.add("the signatures did not change after prctl(PR_PAC_RESET_KEYS)")
    del shared

    # Authentication failures must trap.
    buf = U64(0x5A5A5A5A)
    target = ctypes.addressof(buf)
    good = sign(target, 0x77)
    status = run_trap_child(code, lambda: auth_load(good, 0x77), home, expect=0x5A5A5A5A)
    if status != 0:
        fails.add("loading through a correctly signed pointer failed on CPU%d: %s" % (home, trap_name(status)))
    forged = ret = None
    wrong = next((m for m in range(0x78, 0x78 + 4096) if sign(target, m) != good), None)
    if wrong is None:
        fails.add("PACIA gave the same signature for modifiers 0x77 to 0x%x on CPU%d, no forged pointer can be built" % (0x78 + 4095, home))
    else:
        forged = run_trap_child(code, lambda: auth_load(good, wrong), home)
        if forged not in (16 * SIGILL + 2, 16 * SIGSEGV + 1, 16 * SIGSEGV + 2):
            fails.add("a load through a pointer authenticated with the wrong modifier did not trap on CPU%d: %s" % (home, trap_name(forged)))
    status = run_trap_child(code, code.fn(FN_U64, "pac_ret_ok"), home, expect=1)
    if status != 0:
        fails.add("a pac-ret function did not return on CPU%d: %s" % (home, trap_name(status)))
    ret = run_trap_child(code, code.fn(FN_U64, "pac_ret_corrupt"), home)
    if ret not in (16 * SIGILL + 2, 16 * SIGSEGV + 1, 16 * SIGSEGV + 2):
        fails.add("a return through a corrupted signed return address did not trap on CPU%d: %s" % (home, trap_name(ret)))

    print("span start_ns=%d end_ns=%d" % (start, time.monotonic_ns()))
    print("keys cpu=%d %s" % (home, "".join("%016x" % v for v in signed + gen)))
    if fails:
        fails.summary()
        return 1
    print("result ok cpu=%d cpus=%d passes=%d visits=%d forged_pointer=%s corrupted_return=%s" % (
        home, len(cpus), passes, visited, trap_name(forged), trap_name(ret)))
    return 0


def timed(call, iterations, warmup, samples):
    values = []
    for i in range(warmup + samples):
        start = time.perf_counter_ns()
        call()
        if i >= warmup:
            values.append((time.perf_counter_ns() - start) / iterations)
    return values


def kpi_rows(rows, label, cpu, iterations, values):
    med, low, high = stats(values)
    rows.append((label, med))
    print("kpi metric=%s cpu=%d samples=%d iterations=%d ns_median=%.3f ns_min=%.3f ns_max=%.3f" % (
        label, cpu, len(values), iterations, med, low, high))


def cmd_pac_kpi(args):
    cap, _ = hwcaps()
    if not cap & HWCAP_PACA:
        raise ClientError("the paca hwcap is not set, address authentication is unavailable to user space")
    code = Code(args.workdir)
    cpu = pin(args.cpu)
    n = args.iterations
    rows = []
    for label, name in (("pacia_autia_pair", "kpi_pac"), ("nop_pair", "kpi_nop"),
                        ("pacret_call", "kpi_pacret_call"), ("plain_call", "kpi_plain_call")):
        fn = code.fn(FN_U64_U64, name)
        kpi_rows(rows, label, cpu, n, timed(lambda f=fn: f(n), n, args.warmup, args.samples))
    values = dict(rows)
    print("overhead cpu=%d sign_auth_pair_ns=%.3f pacret_call_ns=%.3f" % (
        cpu, values["pacia_autia_pair"] - values["nop_pair"], values["pacret_call"] - values["plain_call"]))
    return 0


# --------------------------------------------------------------- BTI

def smaps_flags(addr):
    """Return the VmFlags of the mapping starting at addr."""
    start = "%x-" % addr
    found = False
    with open("/proc/self/smaps", "r", encoding="utf-8", errors="replace") as handle:
        for line in handle:
            if line.startswith(start):
                found = True
            elif found and line.startswith("VmFlags:"):
                return line.split()[1:]
    raise ClientError("mapping 0x%x is not in /proc/self/smaps" % addr)


def cmd_bti_worker(args):
    _, cap2 = hwcaps()
    if not cap2 & HWCAP2_BTI:
        raise ClientError("the bti hwcap is not set, BTI is unavailable to user space")
    code = Code(args.workdir, guarded=True)
    cpus = cpu_list(args.cpus)
    home = pin(args.cpu)
    go_barrier(args.go, args.go_timeout)
    start = time.monotonic_ns()
    busy_until = time.monotonic() + args.seconds
    fails = Failures()
    if "bt" not in smaps_flags(code.guarded):
        fails.add("the PROT_BTI mapping at 0x%x has no bt VmFlag" % code.guarded)
    if "bt" in smaps_flags(code.base):
        fails.add("the mapping at 0x%x without PROT_BTI has the bt VmFlag" % code.base)
    # Calls that must not trap run in a child too, so a wrong trap becomes a
    # named status instead of killing this worker.
    status = run_trap_child(code, code.fn(FN_U64, "nolanding42"), home, expect=42)
    if status != 0:
        fails.add("the routine without a landing pad failed in an unguarded mapping on CPU%d: %s" % (home, trap_name(status)))
    landing = code.fn(FN_U64, "ret42", guarded=True)
    bad = code.fn(FN_U64, "nolanding42", guarded=True)
    traps = {}
    visited = passes = 0
    # --seconds keeps the migrations going for that long, until a failure.
    while passes < args.passes or (not fails and time.monotonic() < busy_until):
        passes += 1
        for cpu in cpus:
            now = pin(cpu)
            if now != cpu:
                fails.add("migration to CPU%d ran on CPU%d" % (cpu, now))
                continue
            visited += 1
            status = run_trap_child(code, landing, cpu, expect=42)
            if status != 0:
                fails.add("an indirect call to a BTI landing pad in a guarded page failed on CPU%d: %s" % (cpu, trap_name(status)))
            status = run_trap_child(code, bad, cpu)
            traps[trap_name(status)] = traps.get(trap_name(status), 0) + 1
            if status != 16 * SIGILL + 1:
                fails.add("an indirect call to a non-landing-pad instruction in a guarded page did not trap with SIGILL/ILL_ILLOPC on CPU%d: %s" % (cpu, trap_name(status)))
    pin(home)
    print("span start_ns=%d end_ns=%d" % (start, time.monotonic_ns()))
    if fails:
        fails.summary()
        return 1
    print("result ok cpu=%d cpus=%d passes=%d visits=%d traps=%s" % (
        home, len(cpus), passes, visited, ",".join("%s:%d" % item for item in sorted(traps.items()))))
    return 0


def cmd_bti_kpi(args):
    _, cap2 = hwcaps()
    if not cap2 & HWCAP2_BTI:
        raise ClientError("the bti hwcap is not set, BTI is unavailable to user space")
    code = Code(args.workdir, guarded=True)
    cpu = pin(args.cpu)
    n = args.iterations
    rows = []
    # The loop and its target come from the same mapping in each case: both
    # mappings share the file's physical pages, and a loop in one calling into
    # the other would also measure the cost of fetching through aliases.
    for label, guarded in (("guarded_indirect_call", True), ("unguarded_indirect_call", False)):
        loop = code.fn(FN_U64_U64_U64, "kpi_indirect", guarded)
        target = code.addr("leaf_bti", guarded)
        kpi_rows(rows, label, cpu, n, timed(lambda f=loop, t=target: f(n, t), n, args.warmup, args.samples))
    values = dict(rows)
    print("overhead cpu=%d guarded_call_ns=%.3f" % (
        cpu, values["guarded_indirect_call"] - values["unguarded_indirect_call"]))
    return 0


# --------------------------------------------------------------- CPU features

HWCAP_SVE = 1 << 22
HWCAP2_SME = 1 << 23
PR_SVE_GET_VL = 51
PR_SME_GET_VL = 64
PR_VL_LEN_MASK = 0xFFFF
MPIDR_EMULATED = 1 << 31

# HWCAPs derived from one ID register field, from arm64_elf_hwcaps[] in
# arch/arm64/kernel/cpufeature.c: (name in /proc/cpuinfo, AT_HWCAP word 1 or
# 2, bit, register, lowest field bit, signed field, minimum). The kernel sets
# the HWCAP when the sanitised field is at least the minimum, and the same
# field is visible in the EL0 view of the register.
HWCAP_FIELDS = (
    ("fp", 1, 0, "ID_AA64PFR0_EL1", 16, True, 0),
    ("asimd", 1, 1, "ID_AA64PFR0_EL1", 20, True, 0),
    ("aes", 1, 3, "ID_AA64ISAR0_EL1", 4, False, 1),
    ("pmull", 1, 4, "ID_AA64ISAR0_EL1", 4, False, 2),
    ("sha1", 1, 5, "ID_AA64ISAR0_EL1", 8, False, 1),
    ("sha2", 1, 6, "ID_AA64ISAR0_EL1", 12, False, 1),
    ("crc32", 1, 7, "ID_AA64ISAR0_EL1", 16, False, 1),
    ("atomics", 1, 8, "ID_AA64ISAR0_EL1", 20, False, 2),
    ("fphp", 1, 9, "ID_AA64PFR0_EL1", 16, True, 1),
    ("asimdhp", 1, 10, "ID_AA64PFR0_EL1", 20, True, 1),
    ("asimdrdm", 1, 12, "ID_AA64ISAR0_EL1", 28, False, 1),
    ("jscvt", 1, 13, "ID_AA64ISAR1_EL1", 12, False, 1),
    ("fcma", 1, 14, "ID_AA64ISAR1_EL1", 16, False, 1),
    ("lrcpc", 1, 15, "ID_AA64ISAR1_EL1", 20, False, 1),
    ("dcpop", 1, 16, "ID_AA64ISAR1_EL1", 0, False, 1),
    ("sha3", 1, 17, "ID_AA64ISAR0_EL1", 32, False, 1),
    ("sm3", 1, 18, "ID_AA64ISAR0_EL1", 36, False, 1),
    ("sm4", 1, 19, "ID_AA64ISAR0_EL1", 40, False, 1),
    ("asimddp", 1, 20, "ID_AA64ISAR0_EL1", 44, False, 1),
    ("sha512", 1, 21, "ID_AA64ISAR0_EL1", 12, False, 2),
    ("sve", 1, 22, "ID_AA64PFR0_EL1", 32, False, 1),
    ("asimdfhm", 1, 23, "ID_AA64ISAR0_EL1", 48, False, 1),
    ("dit", 1, 24, "ID_AA64PFR0_EL1", 48, False, 1),
    ("uscat", 1, 25, "ID_AA64MMFR2_EL1", 32, False, 1),
    ("ilrcpc", 1, 26, "ID_AA64ISAR1_EL1", 20, False, 2),
    ("flagm", 1, 27, "ID_AA64ISAR0_EL1", 52, False, 1),
    ("ssbs", 1, 28, "ID_AA64PFR1_EL1", 4, False, 2),
    ("sb", 1, 29, "ID_AA64ISAR1_EL1", 36, False, 1),
    ("dcpodp", 2, 0, "ID_AA64ISAR1_EL1", 0, False, 2),
    ("flagm2", 2, 7, "ID_AA64ISAR0_EL1", 52, False, 2),
    ("frint", 2, 8, "ID_AA64ISAR1_EL1", 32, False, 1),
    ("i8mm", 2, 13, "ID_AA64ISAR1_EL1", 52, False, 1),
    ("bf16", 2, 14, "ID_AA64ISAR1_EL1", 44, False, 1),
    ("dgh", 2, 15, "ID_AA64ISAR1_EL1", 48, False, 1),
    ("rng", 2, 16, "ID_AA64ISAR0_EL1", 60, False, 1),
    ("bti", 2, 17, "ID_AA64PFR1_EL1", 0, False, 1),
    ("ecv", 2, 19, "ID_AA64MMFR0_EL1", 60, False, 1),
    ("afp", 2, 20, "ID_AA64MMFR1_EL1", 44, False, 1),
    ("sme", 2, 23, "ID_AA64PFR1_EL1", 24, False, 1),
)

# PACA and PACG are set when any of their fields is implemented.
HWCAP_ANY_FIELDS = (
    ("paca", 1, 30, (("ID_AA64ISAR1_EL1", 4), ("ID_AA64ISAR1_EL1", 8), ("ID_AA64ISAR2_EL1", 12))),
    ("pacg", 1, 31, (("ID_AA64ISAR1_EL1", 24), ("ID_AA64ISAR1_EL1", 28), ("ID_AA64ISAR2_EL1", 8))),
)

# Fields the kernel hides from EL0 (FTR_HIDDEN with safe value 0), so the
# emulated read must return 0 whatever the CPU implements.
MASKED_FIELDS = (
    ("ID_AA64ISAR0_EL1", 56, "TLB"),
    ("ID_AA64MMFR0_EL1", 56, "FGT"),
    ("ID_AA64MMFR0_EL1", 44, "EXS"),
    ("ID_AA64MMFR2_EL1", 40, "FWB"),
    ("ID_AA64MMFR2_EL1", 36, "IDS"),
    ("ID_AA64MMFR2_EL1", 24, "NV"),
)

# Not compared between a KVM guest and the host EL0 view: errata workarounds
# clear the BF16 and SSBS user view only (user_feature_fixup()), and the host
# shows SVE, SME and BTI only when its kernel is built with them
# (FTR_VISIBLE_IF_IS_ENABLED), while a guest may still see the CPU's fields.
KVM_UNCOMPARED_HWCAPS = ("bf16", "ssbs", "sve", "sme", "bti")

# arm64 KVM ioctls and the KVM_REG_ARM64 | KVM_REG_SIZE_U64 |
# KVM_REG_ARM64_SYSREG register id of op0 3, op1 0, CRn 0.
KVM_GET_API_VERSION = 0xAE00
KVM_CREATE_VM = 0xAE01
KVM_CREATE_VCPU = 0xAE41
KVM_ARM_VCPU_INIT = 0x4020AEAE
KVM_ARM_PREFERRED_TARGET = 0x8020AEAF
KVM_GET_ONE_REG = 0x4010AEAB
KVM_SYSREG_ID = 0x6030000000130000 | 3 << 14


def field(value, low, signed=False):
    raw = (value >> low) & 0xF
    return raw - 16 if signed and raw >= 8 else raw


def check(name, status, message):
    print("check %s %s %s" % (name, status, message), flush=True)
    return status


def read_id_view(code, cpus):
    """MRS every ID_REGISTERS entry on each CPU, in a trap child so that a
    read the kernel does not emulate is reported, not fatal. Return
    {cpu: {register: value}} and the CPUs that failed with their reason."""
    names = [name for name, _, _ in ID_REGISTERS]
    calls = [code.fn(FN_U64, "mrs_" + name.lower()) for name in names]
    shared = mmap.mmap(-1, PAGE)
    views, errors = {}, {}

    def read_all():
        struct.pack_into("<q", shared, 0, LIBC.sched_getcpu())
        for index, call in enumerate(calls):
            struct.pack_into("<q", shared, 8, index)
            struct.pack_into("<Q", shared, 24 + 8 * index, call())
        struct.pack_into("<q", shared, 8, len(calls))
        struct.pack_into("<q", shared, 16, LIBC.sched_getcpu())
        return 0

    for cpu in cpus:
        shared[:] = b"\xff" * PAGE
        status = run_trap_child(code, read_all, cpu, expect=0)
        before, done, after = struct.unpack_from("<qqq", shared, 0)
        if status != 0:
            where = names[done] if 0 <= done < len(names) else "setup"
            errors[cpu] = "MRS %s %s" % (where, trap_name(status))
            continue
        if before != cpu or after != cpu:
            errors[cpu] = "pinned reads ran on CPU%d and CPU%d" % (before, after)
            continue
        views[cpu] = dict(zip(names, struct.unpack_from("<%dQ" % len(names), shared, 24)))
    del shared
    return views, errors


def read_cpuinfo(path):
    """Return {cpu: {key: value}} from the per-processor blocks."""
    blocks, current = {}, None
    with open(path) as handle:
        for line in handle:
            key, sep, value = line.partition(":")
            if not sep:
                continue
            key, value = key.strip(), value.strip()
            if key == "processor" and value.isdigit():
                current = blocks.setdefault(int(value), {})
            elif current is not None:
                current[key] = value
    return blocks


def read_sysfs_identification(root, cpu):
    regs = {}
    for name in ("midr_el1", "revidr_el1"):
        path = os.path.join(root, "cpu%d" % cpu, "regs", "identification", name)
        try:
            with open(path) as handle:
                regs[name] = handle.read().strip()
        except OSError:
            pass
    return regs


def check_identification(views, cpuinfo, sysfs_root):
    bad, sysfs_cpus = [], 0
    for cpu, view in sorted(views.items()):
        midr = view["MIDR_EL1"]
        print("ident cpu%d MIDR_EL1 0x%016x MPIDR_EL1 0x%016x REVIDR_EL1 0x%016x" % (
            cpu, midr, view["MPIDR_EL1"], view["REVIDR_EL1"]))
        if view["MPIDR_EL1"] != MPIDR_EMULATED:
            bad.append("CPU%d MPIDR_EL1=0x%x, the kernel emulates 0x%x" % (cpu, view["MPIDR_EL1"], MPIDR_EMULATED))
        if view["REVIDR_EL1"] != 0:
            bad.append("CPU%d REVIDR_EL1=0x%x, the kernel emulates 0" % (cpu, view["REVIDR_EL1"]))
        info = cpuinfo.get(cpu, {})
        want = (("CPU implementer", midr >> 24 & 0xFF), ("CPU variant", midr >> 20 & 0xF),
                ("CPU part", midr >> 4 & 0xFFF), ("CPU revision", midr & 0xF))
        for key, value in want:
            try:
                got = int(info[key], 0)
            except (KeyError, ValueError):
                bad.append("CPU%d /proc/cpuinfo has no readable '%s'" % (cpu, key))
                continue
            if got != value:
                bad.append("CPU%d /proc/cpuinfo %s=0x%x, MRS MIDR_EL1 gives 0x%x" % (cpu, key, got, value))
        regs = read_sysfs_identification(sysfs_root, cpu)
        if not regs:
            continue
        sysfs_cpus += 1
        print("sysfs cpu%d midr_el1 %s revidr_el1 %s" % (
            cpu, regs.get("midr_el1", "missing"), regs.get("revidr_el1", "missing")))
        for name, text in sorted(regs.items()):
            try:
                value = int(text, 16)
            except ValueError:
                bad.append("CPU%d sysfs %s=%r is not hexadecimal" % (cpu, name, text))
                continue
            if name == "midr_el1" and value != midr:
                bad.append("CPU%d sysfs midr_el1=0x%x, MRS MIDR_EL1 pinned to it gives 0x%x" % (cpu, value, midr))
        if len(regs) != 2:
            bad.append("CPU%d exports only %s under regs/identification" % (cpu, ",".join(sorted(regs))))
    if bad:
        return check("identification", "FAIL", "; ".join(bad[:6]))
    return check("identification", "PASS", "MRS MIDR_EL1 pinned to each of %d CPUs matches /proc/cpuinfo%s, MPIDR_EL1 and REVIDR_EL1 read the emulated 0x%x and 0" % (
        len(views), " and sysfs on %d CPUs" % sysfs_cpus if sysfs_cpus else " (no sysfs regs/identification)",
        MPIDR_EMULATED))


def check_hwcaps(view, cap, cap2, cpuinfo):
    words = {1: cap, 2: cap2}
    rows, bad, flagged = [], [], 0
    for name, word, bit, reg, low, signed, minimum in HWCAP_FIELDS:
        value = field(view[reg], low, signed)
        rows.append((name, word, bit, "%s[%d:%d]=%d min=%d" % (reg, low + 3, low, value, minimum), int(value >= minimum)))
    for name, word, bit, sources in HWCAP_ANY_FIELDS:
        values = [field(view[reg], low) for reg, low in sources]
        text = " ".join("%s[%d:%d]=%d" % (reg, low + 3, low, v) for (reg, low), v in zip(sources, values))
        rows.append((name, word, bit, text + " min=1(any)", int(max(values) >= 1)))
    cpu_flags = {cpu: set(info.get("Features", "").split()) for cpu, info in cpuinfo.items()}
    for name, word, bit, text, expect in rows:
        have = (words[word] >> bit) & 1
        listed = sorted(cpu for cpu, flags in cpu_flags.items() if name in flags)
        if not cpu_flags:
            shown = "unknown"
        elif len(listed) == len(cpu_flags):
            shown = "1"
        elif not listed:
            shown = "0"
        else:
            shown = "mixed"
        verdict = "ok" if have == expect and shown in ("unknown", str(have)) else "FAIL"
        print("field %s hwcap%s bit %d %s expect=%d hwcap=%d cpuinfo=%s %s" % (
            name, "" if word == 1 else "2", bit, text, expect, have, shown, verdict))
        if have != expect:
            bad.append("%s HWCAP=%d but %s" % (name, have, text))
        if shown not in ("unknown", str(have)):
            flagged += 1
            bad.append("%s HWCAP=%d but /proc/cpuinfo lists it on CPUs %s of %d" % (
                name, have, ",".join(str(c) for c in listed) or "none", len(cpu_flags)))
    status = "FAIL" if bad else "PASS"
    message = "; ".join(bad[:6]) if bad else "%d HWCAP bits agree with the EL0 ID register fields and /proc/cpuinfo Features on %d CPUs" % (len(rows), len(cpu_flags))
    return check("hwcap-fields", status, message)


def check_masked(view):
    bad = ["%s.%s[%d:%d]=%d" % (reg, name, low + 3, low, field(view[reg], low))
           for reg, low, name in MASKED_FIELDS if field(view[reg], low)]
    if bad:
        return check("masked-fields", "FAIL", "EL0 view exposes fields the kernel hides: " + ", ".join(bad))
    return check("masked-fields", "PASS", "%d hidden system fields read as 0 in the EL0 view" % len(MASKED_FIELDS))


def vector_check(code, cpus, name, present, prctl_op, routine, instruction):
    vl = LIBC.prctl(prctl_op, 0, 0, 0, 0)
    vl = vl & PR_VL_LEN_MASK if vl >= 0 else None
    print("vec %s hwcap=%d prctl_vl=%s" % (name, present, vl if vl is not None else "none"))
    bad = []
    call = code.fn(FN_U64, routine)
    if present and not vl:
        bad.append("the %s HWCAP is set but prctl reports no vector length" % name)
    if not present and vl is not None:
        bad.append("prctl reports %s vector length %d without the %s HWCAP" % (name, vl, name))
    for cpu in cpus:
        if present:
            if pin(cpu) != cpu:
                bad.append("could not run on CPU%d" % cpu)
                continue
            got = call()
            print("vec cpu%d %s exit %d" % (cpu, instruction, got))
            if got != vl:
                bad.append("CPU%d %s=%d, prctl vector length %s" % (cpu, instruction, got, vl))
        else:
            status = run_trap_child(code, call, cpu)
            print("vec cpu%d %s %s" % (cpu, instruction, "signal %d" % (status // 16) if 16 * SIGILL <= status < 16 * (SIGILL + 1) else trap_name(status)))
            if not 16 * SIGILL <= status < 16 * (SIGILL + 1):
                bad.append("CPU%d %s without the %s HWCAP: %s, not SIGILL" % (cpu, instruction, name, trap_name(status)))
    if bad:
        return check("vector-" + name, "FAIL", "; ".join(bad[:6]))
    if present:
        return check("vector-" + name, "PASS", "%s on %d CPUs returns the prctl vector length %d bytes" % (instruction, len(cpus), vl))
    return check("vector-" + name, "PASS", "%s raises SIGILL on %d CPUs, matching the absent %s HWCAP and ID field" % (instruction, len(cpus), name))


def check_pac_absent(code, cpus):
    """Without the paca HWCAP, PACIA must trap (no PAuth) or leave the
    pointer unchanged (keys disabled by the kernel) on every CPU."""
    pointer, modifier = PAC_PTRS[0], PAC_MODS[0]
    sign = code.fn(FN_U64_U64_U64, "pac_sign")
    bad = []
    for cpu in cpus:
        status = run_trap_child(code, lambda: sign(pointer, modifier), cpu, expect=pointer)
        print("pac-absent cpu%d pacia %s" % (cpu, trap_name(status)))
        if status == WRONG_VALUE:
            bad.append("CPU%d signs pointers with PACIA although paca is not exposed" % cpu)
        elif status != 0 and not 16 * SIGILL <= status < 16 * (SIGILL + 1):
            bad.append("CPU%d PACIA %s" % (cpu, trap_name(status)))
    if bad:
        return check("pac-absent", "FAIL", "; ".join(bad[:6]))
    return check("pac-absent", "PASS", "PACIA signs nothing on %d CPUs without the paca HWCAP" % len(cpus))


def kvm_ioctl(fd, request, arg, what):
    rc = LIBC.ioctl(fd, request, arg)
    if rc < 0:
        raise fail_errno(what)
    return rc


def kvm_id_view(path):
    """Create a VM with one default vCPU and read its ID_AA64 registers."""
    fds = []
    try:
        try:
            fds.append(os.open(path, os.O_RDWR | os.O_CLOEXEC))
        except OSError as exc:
            raise ClientError("cannot open %s: %s" % (path, exc.strerror)) from exc
        version = kvm_ioctl(fds[0], KVM_GET_API_VERSION, None, "KVM_GET_API_VERSION")
        fds.append(kvm_ioctl(fds[0], KVM_CREATE_VM, None, "KVM_CREATE_VM"))
        init = (ctypes.c_uint32 * 8)()
        kvm_ioctl(fds[1], KVM_ARM_PREFERRED_TARGET, ctypes.addressof(init), "KVM_ARM_PREFERRED_TARGET")
        fds.append(kvm_ioctl(fds[1], KVM_CREATE_VCPU, None, "KVM_CREATE_VCPU"))
        kvm_ioctl(fds[2], KVM_ARM_VCPU_INIT, ctypes.addressof(init), "KVM_ARM_VCPU_INIT target %d" % init[0])
        value = U64()
        one = (U64 * 2)()
        view = {}
        for name, crm, op2 in ID_REGISTERS:
            if not name.startswith("ID_AA64"):
                continue
            one[0] = KVM_SYSREG_ID | crm << 3 | op2
            one[1] = ctypes.addressof(value)
            kvm_ioctl(fds[2], KVM_GET_ONE_REG, ctypes.addressof(one), "KVM_GET_ONE_REG %s" % name)
            view[name] = value.value
        return version, init[0], view
    finally:
        for fd in reversed(fds):
            os.close(fd)


def check_kvm(path, host):
    if not os.path.exists(path):
        return check("kvm", "SKIP", "%s is absent, the kernel runs without KVM (for example under a hypervisor), no guest ID register view to compare" % path)
    if not os.access(path, os.R_OK | os.W_OK):
        return check("kvm", "SKIP", "%s is not read-write for uid %d, run as root for the KVM vCPU view" % (path, os.getuid()))
    try:
        version, target, guest = kvm_id_view(path)
    except ClientError as exc:
        return check("kvm", "FAIL", "%s is present but a default vCPU ID register view could not be read: %s" % (path, exc))
    print("kvm api=%d target=%d" % (version, target))
    for name in sorted(guest):
        print("kvm %s 0x%016x" % (name, guest[name]))
    bad = []
    for name, _, _, reg, low, signed, _ in HWCAP_FIELDS:
        if name in KVM_UNCOMPARED_HWCAPS:
            continue
        g, h = field(guest[reg], low, signed), field(host[reg], low, signed)
        if g > h:
            bad.append("%s %s[%d:%d] guest=%d host=%d" % (name, reg, low + 3, low, g, h))
    if bad:
        return check("kvm", "FAIL", "a default vCPU advertises features the host lacks: " + ", ".join(bad[:8]))
    return check("kvm", "PASS", "default vCPU (target %d) ID registers read through KVM_GET_ONE_REG expose no feature above the host EL0 view" % target)


def cmd_cpu_features(args):
    cap, cap2 = hwcaps()
    print("idregs 1")
    print("hwcap 0x%016x hwcap2 0x%016x cpuid=%d" % (cap, cap2, bool(cap & HWCAP_CPUID)))
    if not cap & HWCAP_CPUID:
        check("emulation", "SKIP", "the cpuid HWCAP is not set, the kernel does not emulate EL0 ID register reads")
        return 0
    code = Code(args.workdir)
    allowed = os.sched_getaffinity(0)
    wanted = cpu_list(args.cpus)
    cpus = [cpu for cpu in wanted if cpu in allowed]
    excluded = [cpu for cpu in wanted if cpu not in allowed]
    print("cpus visited=%s excluded=%s" % (",".join(map(str, cpus)) or "none", ",".join(map(str, excluded)) or "none"))
    if not cpus:
        raise ClientError("none of the CPUs %s is in this task's affinity mask" % args.cpus)
    views, errors = read_id_view(code, cpus)
    for cpu in cpus:
        for name, value in sorted(views.get(cpu, {}).items()):
            if name.startswith("ID_AA64"):
                print("el0 cpu%d %s 0x%016x" % (cpu, name, value))
    results = []
    if errors:
        results.append(check("emulation", "FAIL", "; ".join("CPU%d %s" % item for item in sorted(errors.items()))))
    else:
        results.append(check("emulation", "PASS", "%d emulated ID registers read with MRS on each of %d CPUs" % (len(ID_REGISTERS), len(cpus))))
    if views:
        cpuinfo = read_cpuinfo(args.cpuinfo)
        host = views[min(views)]
        results.append(check_identification(views, cpuinfo, args.sysfs))
        results.append(check_hwcaps(host, cap, cap2, {cpu: cpuinfo.get(cpu, {}) for cpu in views}))
        results.append(check_masked(host))
        good = sorted(views)
        results.append(vector_check(code, good, "sve", bool(cap & HWCAP_SVE), PR_SVE_GET_VL, "sve_rdvl", "rdvl"))
        results.append(vector_check(code, good, "sme", bool(cap2 & HWCAP2_SME), PR_SME_GET_VL, "sme_rdsvl", "rdsvl"))
        if not cap & HWCAP_PACA:
            results.append(check_pac_absent(code, good))
        if args.kvm != "none":
            results.append(check_kvm(args.kvm, host))
    os.sched_setaffinity(0, allowed)
    return 1 if "FAIL" in results else 0


# --------------------------------------------------------------- main

def positive(text):
    value = int(text)
    if value < 1:
        raise argparse.ArgumentTypeError("must be at least 1")
    return value


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = parser.add_subparsers(dest="cmd", required=True)

    def add(name, func, workdir=True):
        cmd = sub.add_parser(name)
        cmd.set_defaults(func=func)
        if workdir:
            cmd.add_argument("--workdir", required=True, help="directory for the routine file")
        return cmd

    def worker_args(cmd):
        cmd.add_argument("--cpu", type=int, help="CPU to run on")
        cmd.add_argument("--go", help="start file to wait for after printing ready")
        cmd.add_argument("--go-timeout", type=float, default=120.0)
        cmd.add_argument("--seconds", type=float, default=0.0,
                         help="keep repeating the measured work for at least this long after the start")

    add("probe", cmd_probe)
    cmd = add("cpu-features", cmd_cpu_features)
    cmd.add_argument("--cpus", required=True, help="CPUs whose EL0 view is read")
    cmd.add_argument("--cpuinfo", default="/proc/cpuinfo")
    cmd.add_argument("--sysfs", default="/sys/devices/system/cpu")
    cmd.add_argument("--kvm", default="/dev/kvm", help="KVM device, none to skip the guest view")
    cmd = add("elfnote", cmd_elfnote, workdir=False)
    cmd.add_argument("paths", nargs="+")
    cmd = add("atomic-init", cmd_atomic_init, workdir=False)
    cmd.add_argument("counter")
    cmd = add("atomic-worker", cmd_atomic_worker)
    cmd.add_argument("--counter", required=True)
    cmd.add_argument("--op", choices=OPS, required=True)
    cmd.add_argument("--iterations", type=positive, required=True)
    cmd.add_argument("--slot", type=int, default=0)
    cmd.add_argument("--workers", type=int, default=0,
                     help="repeat the iterations until this many workers have started")
    worker_args(cmd)
    cmd = add("atomic-verify", cmd_atomic_verify, workdir=False)
    cmd.add_argument("--counter", required=True)
    cmd.add_argument("--expect", type=int,
                     help="expected total, default the sum of the worker iterations in the logs")
    cmd.add_argument("--slot", type=int, default=0)
    cmd.add_argument("logs", nargs="*")
    cmd = add("atomic-kpi", cmd_atomic_kpi)
    cmd.add_argument("--op", choices=READ_OPS + tuple(o + "-private" for o in READ_OPS), required=True)
    cmd.add_argument("--workers", type=positive, required=True)
    cmd.add_argument("--cpus", required=True)
    cmd.add_argument("--iterations", type=positive, default=200000)
    cmd.add_argument("--samples", type=positive, default=7)
    cmd.add_argument("--warmup", type=int, default=1)
    for name, func in (("pac-worker", cmd_pac_worker), ("bti-worker", cmd_bti_worker)):
        cmd = add(name, func)
        cmd.add_argument("--cpus", required=True, help="CPUs to migrate through")
        cmd.add_argument("--passes", type=positive, default=1)
        worker_args(cmd)
    for name, func in (("pac-kpi", cmd_pac_kpi), ("bti-kpi", cmd_bti_kpi)):
        cmd = add(name, func)
        cmd.add_argument("--cpu", type=int)
        cmd.add_argument("--iterations", type=positive, default=1000000)
        cmd.add_argument("--samples", type=positive, default=7)
        cmd.add_argument("--warmup", type=int, default=1)
    args = parser.parse_args()
    try:
        return args.func(args)
    except (ClientError, OSError) as exc:
        print("arm64_hardening_client: %s" % exc, file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
