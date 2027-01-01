#!/usr/bin/env python3
# Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
# SPDX-License-Identifier: BSD-3-Clause
"""Userspace drivers for the kernel lock implementations every image builds.

Every subcommand prints "key=value" lines and "CHECK name=<n> result=PASS|FAIL
expected=<e> observed=<o>" lines on stdout and ends with "status=OK",
"status=FAIL" or "status=UNAVAILABLE reason=<why>".
Exit codes: 0 OK, 1 a check failed, 2 usage or runtime error, 3 unavailable.

  probe      python, ctypes, the SYS_futex number, FUTEX_WAIT/FUTEX_WAKE and
             FUTEX_LOCK_PI on a shared word, OFD locks, SCHED_FIFO range, CPUs.
  mutex      N processes each run M times: lock; non-atomic read-modify-write
             of a shared counter; unlock. The lock is a word in a MAP_SHARED
             mapping: an atomic test-and-set fast path (libc
             pthread_spin_trylock/unlock on that word), FUTEX_WAIT to sleep
             while it is held and FUTEX_WAKE after every unlock
             (kernel/futex/waitwake.c). A watchdog reports any waiter that
             sleeps while the word is free, and the wake accounting must
             balance: FUTEX_WAKE returns the waiters it dequeued, and
             __futex_wait returns 0 only to a dequeued waiter.
  pi         FUTEX_LOCK_PI/FUTEX_UNLOCK_PI (kernel/futex/pi.c,
             kernel/locking/rtmutex.c): a low SCHED_FIFO holder, a medium
             SCHED_FIFO CPU hog and a high SCHED_FIFO waiter on one CPU.
  filelocks  flock, POSIX fcntl and OFD locks across processes (fs/locks.c).
  paths      rename/link/unlink, mmap/fault/munmap and pipe load, each worker
             with its own invariant (fs/namei.c, mm/, fs/pipe.c).
  kpi        futex lock/unlock throughput uncontended and contended, and
             FUTEX_WAKE to waiter-return latency.

Times come from CLOCK_MONOTONIC. Scratch files live in --dir only.
"""

import argparse
import errno
import fcntl
import os
import select
import signal
import struct
import sys
import time

try:
    import ctypes
    import ctypes.util
    CTYPES_ERROR = ""
except ImportError as exc:  # python3-ctypes is a separate Yocto package
    ctypes = None
    CTYPES_ERROR = str(exc)

try:
    import threading
except ImportError:
    threading = None

# SYS_futex per machine (include/uapi/asm-generic/unistd.h: 98 for arm64 and
# riscv, arch/x86/entry/syscalls: 202, arch/arm/tools/syscall.tbl: 240).
SYS_FUTEX = {"aarch64": 98, "arm64": 98, "riscv64": 98, "x86_64": 202,
             "armv7l": 240, "armv8l": 240, "armv6l": 240, "i686": 240, "i386": 240}
FUTEX_WAIT = 0
FUTEX_WAKE = 1
FUTEX_LOCK_PI = 6
FUTEX_UNLOCK_PI = 7
FUTEX_TRYLOCK_PI = 8
FUTEX_WAITERS = 0x80000000
FUTEX_OWNER_DIED = 0x40000000
FUTEX_TID_MASK = 0x3FFFFFFF
PROT_RW = 0x3
MAP_SHARED = 0x01
MAP_PRIVATE = 0x02
MAP_ANONYMOUS = 0x20
MADV_DONTNEED = 4
# include/uapi/asm-generic/fcntl.h
F_OFD_GETLK = getattr(fcntl, "F_OFD_GETLK", 36)
F_OFD_SETLK = getattr(fcntl, "F_OFD_SETLK", 37)
F_OFD_SETLKW = getattr(fcntl, "F_OFD_SETLKW", 38)
# struct flock on LP64: short l_type, short l_whence, off_t l_start,
# off_t l_len, pid_t l_pid, padded to 32 bytes.
FLOCK_FMT = "@hhqqi4x"
MAX_RT_PRIO = 100  # include/linux/sched/prio.h
PTHREAD_PROCESS_SHARED = 1

LIBC = None
TAS = None


class Unavailable(Exception):
    pass


class UsageError(Exception):
    pass


def out(key, value):
    sys.stdout.write("%s=%s\n" % (key, value))
    sys.stdout.flush()


def now_ns():
    return time.monotonic_ns()


def clean(text):
    """One line: CHECK and status lines are parsed up to the end of line."""
    return str(text).replace("\n", " ").replace("\r", " ")


class Checks(object):
    """Collect CHECK lines; the shell records each one as a subcheck."""

    def __init__(self):
        self.failed = 0
        self.names = []

    def add(self, name, ok, expected, observed):
        self.names.append(name)
        if not ok:
            self.failed += 1
        sys.stdout.write("CHECK name=%s result=%s expected=%s observed=%s\n" % (
            name, "PASS" if ok else "FAIL", clean(expected), clean(observed)))
        sys.stdout.flush()
        return ok


def libc():
    global LIBC
    if LIBC is None:
        if ctypes is None:
            raise Unavailable("python3 ctypes module is not importable (%s); the image must ship "
                              "python3-ctypes" % clean(CTYPES_ERROR))
        LIBC = ctypes.CDLL(None, use_errno=True)
        LIBC.syscall.restype = ctypes.c_long
        LIBC.mmap.restype = ctypes.c_void_p
        LIBC.mmap.argtypes = [ctypes.c_void_p, ctypes.c_size_t, ctypes.c_int, ctypes.c_int,
                              ctypes.c_int, ctypes.c_long]
        LIBC.munmap.restype = ctypes.c_int
        LIBC.munmap.argtypes = [ctypes.c_void_p, ctypes.c_size_t]
        LIBC.madvise.restype = ctypes.c_int
        LIBC.madvise.argtypes = [ctypes.c_void_p, ctypes.c_size_t, ctypes.c_int]
        LIBC.memset.restype = ctypes.c_void_p
        LIBC.memset.argtypes = [ctypes.c_void_p, ctypes.c_int, ctypes.c_size_t]
        LIBC.memcmp.restype = ctypes.c_int
        LIBC.memcmp.argtypes = [ctypes.c_void_p, ctypes.c_void_p, ctypes.c_size_t]
    return LIBC


def tas_funcs():
    """Atomic test-and-set on a 32-bit word: pthread_spin_trylock (acquire
    compare-and-swap from the free value) and pthread_spin_unlock (release
    store of the free value), from libc, else libpthread on older glibc.
    The free value is what pthread_spin_init stores: 0 for generic glibc
    (arm64) and musl, 1 for x86-64 glibc."""
    global TAS
    if TAS is not None:
        return TAS
    candidates = [("libc", libc())]
    name = ctypes.util.find_library("pthread")
    if name:
        try:
            candidates.append((name, ctypes.CDLL(name, use_errno=True)))
        except OSError:
            pass
    for label, lib in candidates:
        try:
            init = lib.pthread_spin_init
            trylock = lib.pthread_spin_trylock
            unlock = lib.pthread_spin_unlock
        except AttributeError:
            continue
        init.restype = ctypes.c_int
        init.argtypes = [ctypes.c_void_p, ctypes.c_int]
        trylock.restype = ctypes.c_int
        trylock.argtypes = [ctypes.c_void_p]
        unlock.restype = ctypes.c_int
        unlock.argtypes = [ctypes.c_void_p]
        TAS = (trylock, unlock, label, init)
        return TAS
    raise Unavailable("no pthread_spin_trylock/pthread_spin_unlock in libc or libpthread for the "
                      "atomic test-and-set")


def sys_futex_nr():
    machine = os.uname().machine
    if machine not in SYS_FUTEX:
        raise Unavailable("SYS_futex number unknown for machine %s" % machine)
    return SYS_FUTEX[machine]


def futex(uaddr, op, val, timeout=None, uaddr2=0, val3=0):
    """Return (result, errno)."""
    lib = libc()
    ctypes.set_errno(0)
    ret = lib.syscall(ctypes.c_long(sys_futex_nr()), ctypes.c_void_p(uaddr), ctypes.c_long(op),
                      ctypes.c_long(val), ctypes.c_void_p(timeout), ctypes.c_void_p(uaddr2),
                      ctypes.c_long(val3))
    return ret, (ctypes.get_errno() if ret < 0 else 0)


def errname(code):
    return errno.errorcode.get(code, str(code)) if code else "0"


class Shm(object):
    """An anonymous MAP_SHARED mapping that forked children share."""

    def __init__(self, size):
        lib = libc()
        self.size = size
        addr = lib.mmap(None, size, PROT_RW, MAP_SHARED | MAP_ANONYMOUS, -1, 0)
        if addr is None or addr == ctypes.c_void_p(-1).value:
            raise Unavailable("anonymous MAP_SHARED mmap of %d bytes failed: %s" % (
                size, errname(ctypes.get_errno())))
        self.addr = addr
        self.used = 0

    def u32(self, count):
        return self._take(ctypes.c_uint32, count, 4)

    def u64(self, count):
        return self._take(ctypes.c_uint64, count, 8)

    def _take(self, ctype, count, align):
        self.used = (self.used + align - 1) // align * align
        if self.used + count * align > self.size:
            raise UsageError("shared mapping too small")
        arr = (ctype * count).from_address(self.addr + self.used)
        addr = self.addr + self.used
        self.used += count * align
        return arr, addr


def percentile(sorted_values, pct):
    if not sorted_values:
        return 0
    idx = int(round((pct / 100.0) * (len(sorted_values) - 1)))
    return sorted_values[idx]


def proc_text(path):
    try:
        with open(path) as f:
            return f.read()
    except (IOError, OSError) as exc:
        return "unreadable(%s)" % clean(exc)


def task_diag(pid, label):
    """Print wchan, state and kernel stack of a stuck task."""
    status = proc_text("/proc/%d/status" % pid)
    state = ""
    for line in status.splitlines():
        if line.startswith("State:"):
            state = line.split(":", 1)[1].strip()
    out("%s_pid" % label, pid)
    out("%s_state" % label, clean(state))
    out("%s_wchan" % label, clean(proc_text("/proc/%d/wchan" % pid)))
    for line in proc_text("/proc/%d/stack" % pid).splitlines()[:16]:
        sys.stdout.write("%s_stack %s\n" % (label, line.strip()))
    sys.stdout.flush()


# Signals whose default action dumps core: a child ended by one crashed, and
# the runner looks up its backtrace (a SIGKILL from the client is not one).
CORE_SIGNALS = frozenset(getattr(signal, name) for name in (
    "SIGQUIT", "SIGILL", "SIGTRAP", "SIGABRT", "SIGBUS", "SIGFPE", "SIGSEGV", "SIGSYS")
    if hasattr(signal, name))


def note_crash(pid, status):
    if os.WIFSIGNALED(status) and os.WTERMSIG(status) in CORE_SIGNALS:
        out("crashed_pid", "%d signal=%d" % (pid, os.WTERMSIG(status)))


def reap(pids, deadline_ns):
    """Wait for child pids until the deadline; return {pid: status or None}."""
    result = {}
    pending = set(pids)
    while pending:
        for pid in list(pending):
            try:
                done, status = os.waitpid(pid, os.WNOHANG)
            except ChildProcessError:
                done, status = pid, 0
            if done:
                result[pid] = status
                pending.discard(pid)
                note_crash(pid, status)
        if not pending or now_ns() >= deadline_ns:
            break
        time.sleep(0.02)
    for pid in pending:
        result[pid] = None
    return result


def kill_all(pids):
    for pid in pids:
        try:
            os.kill(pid, signal.SIGKILL)
        except OSError:
            pass
    for pid in pids:
        try:
            os.waitpid(pid, 0)
        except OSError:
            pass


def exit_text(status):
    if status is None:
        return "running"
    if os.WIFSIGNALED(status):
        return "signal%d" % os.WTERMSIG(status)
    return "exit%d" % os.WEXITSTATUS(status)


def child_run(func, *args):
    """Fork; the child runs func and _exits with its return code."""
    pid = os.fork()
    if pid == 0:
        code = 2
        try:
            code = func(*args)
        except BaseException as exc:  # report, never unwind into the parent code
            sys.stdout.write("child_error pid=%d error=%s\n" % (os.getpid(), clean(repr(exc))))
            sys.stdout.flush()
        os._exit(code if isinstance(code, int) else 2)
    return pid


# ---------------------------------------------------------------- futex mutex
# Per-worker slot in the shared mapping (u64 fields).
F_STATE, F_SINCE, F_DONE, F_MAXWAIT, F_SLEEPS, F_WOKEN, F_EAGAIN, F_EINTR, F_OTHER, \
    F_OVERLAP, F_CONTENDED, F_FINISHED, F_LASTERR, F_BEAT = range(14)
SLOT = 16


class FutexMutex(object):
    """Test-and-set fast path, FUTEX_WAIT to sleep, FUTEX_WAKE on unlock."""

    def __init__(self, word, addr):
        self.word = word
        self.addr = addr
        self.trylock, self.unlock_tas, _, init = tas_funcs()
        if init(addr, PTHREAD_PROCESS_SHARED) != 0:
            raise Unavailable("pthread_spin_init(PTHREAD_PROCESS_SHARED) failed")
        self.free = word[0]

    def lock(self, slot):
        if self.trylock(self.addr) == 0:
            return 0
        start = now_ns()
        slot[F_SINCE] = start
        slot[F_STATE] = 1
        while True:
            value = self.word[0]
            if value != self.free:
                ret, err = futex(self.addr, FUTEX_WAIT, value)
                if ret == 0:
                    slot[F_SLEEPS] += 1
                elif err == errno.EAGAIN:
                    slot[F_EAGAIN] += 1
                elif err == errno.EINTR:
                    slot[F_EINTR] += 1
                else:
                    slot[F_OTHER] += 1
                    slot[F_LASTERR] = err
            if self.trylock(self.addr) == 0:
                break
        slot[F_STATE] = 0
        slot[F_CONTENDED] += 1
        return now_ns() - start

    def unlock(self, slot):
        self.unlock_tas(self.addr)
        ret, err = futex(self.addr, FUTEX_WAKE, 1)
        if ret > 0:
            slot[F_WOKEN] += ret
        elif ret < 0:
            slot[F_OTHER] += 1
            slot[F_LASTERR] = err


def mutex_worker(idx, mtx, counter, owner, slot, iterations, yield_every, wait_file, run_until):
    waits = []
    me = idx + 1
    done = 0
    while True:
        if iterations and done >= iterations:
            break
        if run_until and now_ns() >= run_until:
            break
        waited = mtx.lock(slot)
        if waited:
            waits.append(waited)
            if waited > slot[F_MAXWAIT]:
                slot[F_MAXWAIT] = waited
        if owner[0] != 0:
            slot[F_OVERLAP] += 1
        owner[0] = me
        value = counter[0]          # non-atomic read-modify-write
        if yield_every and done % yield_every == yield_every - 1:
            os.sched_yield()        # get preempted inside the critical section
        counter[0] = value + 1
        if owner[0] != me:
            slot[F_OVERLAP] += 1
        owner[0] = 0
        mtx.unlock(slot)
        done += 1
        slot[F_DONE] = done
        slot[F_BEAT] += 1
    if wait_file:
        with open(wait_file, "w") as f:
            f.write("\n".join(str(w) for w in waits))
    slot[F_FINISHED] = 1
    return 0


def run_mutex(workers, iterations, seconds, bound_ms, timeout_s, yield_every, wait_dir, label, checks):
    """Run the futex mutex; return a dict of results (also printed)."""
    shm = Shm(4096 + workers * SLOT * 8 + 64)
    word, word_addr = shm.u32(1)
    shm.u32(15)  # keep the lock word alone in its cache line
    counter, _ = shm.u64(1)
    owner, _ = shm.u64(1)
    slots_arr, _ = shm.u64(workers * SLOT)
    mtx = FutexMutex(word, word_addr)
    slots = []
    for i in range(workers):
        slots.append((ctypes.c_uint64 * SLOT).from_address(ctypes.addressof(slots_arr) + i * SLOT * 8))
    bound_ns = bound_ms * 1000000
    run_until = 0
    start = now_ns()
    if seconds:
        run_until = start + int(seconds * 1e9)
    pids = []
    for i in range(workers):
        wait_file = os.path.join(wait_dir, "%s-waits-%d.txt" % (label, i)) if wait_dir else ""
        pids.append(child_run(mutex_worker, i, mtx, counter, owner, slots[i], iterations,
                              yield_every, wait_file, run_until))
    deadline = start + int(timeout_s * 1e9)
    stuck = []
    lost = []
    stuck_wait = 0
    while True:
        finished = sum(1 for s in slots if s[F_FINISHED])
        if finished == workers:
            break
        t = now_ns()
        for i, s in enumerate(slots):
            if s[F_STATE] == 1:
                stuck_wait = max(stuck_wait, t - s[F_SINCE]) if i in stuck else stuck_wait
            if s[F_STATE] == 1 and t - s[F_SINCE] > bound_ns and i not in stuck:
                stuck.append(i)
                stuck_wait = max(stuck_wait, t - s[F_SINCE])
                free = word[0] == mtx.free
                out("%s_stuck_worker" % label, "%d wait_ms=%d lock_word=0x%x free_value=0x%x" % (
                    i, (t - s[F_SINCE]) // 1000000, word[0], mtx.free))
                task_diag(pids[i], "%s_worker%d" % (label, i))
                if free:
                    time.sleep(0.05)
                    if s[F_STATE] == 1 and word[0] == mtx.free:
                        lost.append(i)
        if t >= deadline:
            break
        time.sleep(0.05)
    elapsed = now_ns() - start
    status = reap(pids, now_ns() + 2 * 1000000000)
    unfinished = [i for i, s in enumerate(slots) if not s[F_FINISHED]]
    for i in unfinished:
        task_diag(pids[i], "%s_unfinished%d" % (label, i))
    kill_all([p for p in pids if status.get(p) is None])
    total_done = sum(int(s[F_DONE]) for s in slots)
    expected = total_done if seconds else workers * iterations
    sleeps = sum(int(s[F_SLEEPS]) for s in slots)
    woken = sum(int(s[F_WOKEN]) for s in slots)
    overlaps = sum(int(s[F_OVERLAP]) for s in slots)
    others = sum(int(s[F_OTHER]) for s in slots)
    maxwait = max([int(s[F_MAXWAIT]) for s in slots] + [stuck_wait])
    waits = []
    if wait_dir:
        for i in range(workers):
            path = os.path.join(wait_dir, "%s-waits-%d.txt" % (label, i))
            try:
                with open(path) as f:
                    waits.extend(int(x) for x in f.read().split())
            except (IOError, OSError, ValueError):
                pass
    waits.sort()
    res = {
        "workers": workers, "iterations": iterations, "counter": int(counter[0]),
        "expected": expected, "done": total_done, "elapsed_ms": elapsed // 1000000,
        "ops_per_s": int(total_done * 1e9 / elapsed) if elapsed else 0,
        "contended": sum(int(s[F_CONTENDED]) for s in slots), "wait_sleeps": sleeps,
        "wake_woken": woken, "eagain": sum(int(s[F_EAGAIN]) for s in slots),
        "eintr": sum(int(s[F_EINTR]) for s in slots), "other_errors": others,
        "overlaps": overlaps, "max_wait_ms": maxwait / 1e6,
        "p50_wait_us": percentile(waits, 50) / 1e3, "p99_wait_us": percentile(waits, 99) / 1e3,
        "stuck": len(stuck), "lost_wakeups": len(lost), "unfinished": len(unfinished),
        "bound_ms": bound_ms, "tas": tas_funcs()[2],
    }
    for key in sorted(res):
        out("%s_%s" % (label, key), res[key])
    for i, s in enumerate(slots):
        out("%s_worker%d" % (label, i), "pid=%d done=%d contended=%d sleeps=%d max_wait_ms=%.3f exit=%s" % (
            pids[i], s[F_DONE], s[F_CONTENDED], s[F_SLEEPS], s[F_MAXWAIT] / 1e6,
            exit_text(status.get(pids[i]))))
    if checks is not None:
        checks.add("%s_counter" % label, res["counter"] == expected and not unfinished and total_done > 0,
                   "counter=%d(%s)" % (expected, "rounds done" if seconds else "workers*iterations"),
                   "counter=%d done=%d unfinished=%d" % (res["counter"], total_done, len(unfinished)))
        checks.add("%s_exclusive" % label, overlaps == 0, "overlaps=0",
                   "overlaps=%d" % overlaps)
        checks.add("%s_wait_bound" % label, maxwait <= bound_ns and not stuck,
                   "max_wait<=%dms(generic_bound)" % bound_ms,
                   "max_wait_ms=%.3f stuck=%d" % (maxwait / 1e6, len(stuck)))
        checks.add("%s_no_lost_wakeup" % label, not lost and not unfinished and sleeps == woken,
                   "lost=0 unfinished=0 wait_returned_0==wake_dequeued",
                   "lost=%d unfinished=%d wait_returned_0=%d wake_dequeued=%d" % (
                       len(lost), len(unfinished), sleeps, woken))
        checks.add("%s_futex_errors" % label, others == 0, "unexpected_futex_errno=0",
                   "unexpected=%d last=%s" % (others, errname(max(int(s[F_LASTERR]) for s in slots))))
    return res


# ------------------------------------------------------------------ PI futex
def read_prio(pid):
    """Effective priority: /proc/<pid>/sched "prio" (p->prio) and
    /proc/<pid>/stat field 18 (p->prio - MAX_RT_PRIO)."""
    sched_prio = None
    stat_prio = None
    for line in proc_text("/proc/%d/sched" % pid).splitlines():
        key, _, value = line.partition(":")
        if key.strip() == "prio":
            try:
                sched_prio = int(value.strip())
            except ValueError:
                pass
    text = proc_text("/proc/%d/stat" % pid)
    rparen = text.rfind(")")
    if rparen > 0:
        fields = text[rparen + 2:].split()
        try:
            stat_prio = int(fields[15])  # field 18 counted from pid
        except (IndexError, ValueError):
            pass
    return sched_prio, stat_prio


def set_fifo(prio, cpu):
    os.sched_setaffinity(0, {cpu})
    os.sched_setscheduler(0, os.SCHED_FIFO, os.sched_param(prio))


def pi_holder(cpu, prio, word, addr, flags, rec, hold_ns, limit_ns):
    set_fifo(prio, cpu)
    me = os.getpid()
    ret, err = futex(addr, FUTEX_LOCK_PI, 0)
    rec[0] = ret
    rec[1] = err
    rec[2] = word[0]
    if ret != 0:
        flags[0] = 9
        return 1
    ret, err = futex(addr, FUTEX_LOCK_PI, 0)  # self relock: pi.c futex_lock_pi_atomic
    rec[3] = err if ret < 0 else 0
    flags[0] = 1                                # locked, parent may continue
    deadline = now_ns() + limit_ns
    # The medium hog keeps this task off the CPU until the high waiter blocks
    # in FUTEX_LOCK_PI and boosts it, so flags[7] is first seen boosted. The
    # FUTEX_WAITERS bit is no signal: a failed FUTEX_TRYLOCK_PI sets it too
    # (pi.c futex_lock_pi_atomic).
    while flags[7] == 0:
        flags[4] += 1                           # progress while not boosted
        if now_ns() > deadline:
            break
    boosted_at = now_ns()
    sp, st = read_prio(me)
    rec[4] = sp if sp is not None else 9999
    rec[5] = (st + 1000) if st is not None else 9999
    flags[1] = 1                                # saw the waiter
    end = boosted_at + hold_ns
    while now_ns() < end:
        flags[4] += 1
    ret, err = futex(addr, FUTEX_UNLOCK_PI, 0)
    rec[6] = err if ret < 0 else 0
    sp, st = read_prio(me)
    rec[7] = sp if sp is not None else 9999
    rec[8] = (st + 1000) if st is not None else 9999
    flags[2] = 1
    return 0


def pi_hog(cpu, prio, flags, limit_ns):
    set_fifo(prio, cpu)
    flags[3] = 1
    deadline = now_ns() + limit_ns
    while not flags[5] and now_ns() < deadline:
        flags[6] += 1
    flags[3] = 2
    return 0


def pi_waiter(cpu, prio, word, addr, flags, rec):
    set_fifo(prio, cpu)
    me = os.getpid()
    flags[7] = 1
    t0 = now_ns()
    ret, err = futex(addr, FUTEX_LOCK_PI, 0)
    t1 = now_ns()
    rec[10] = t1 - t0
    rec[11] = err if ret < 0 else 0
    rec[12] = word[0]
    rec[13] = me
    flags[7] = 2
    ret, err = futex(addr, FUTEX_UNLOCK_PI, 0)
    rec[14] = err if ret < 0 else 0
    rec[15] = word[0]
    return 0


def cmd_pi(args):
    checks = Checks()
    tas_funcs()
    cpus = sorted(os.sched_getaffinity(0))
    if len(cpus) < 2:
        raise Unavailable("priority inheritance needs a second CPU for the observer; allowed CPUs %s" % cpus)
    cpu = cpus[-1] if args.cpu is None else args.cpu
    if cpu not in cpus:
        raise UsageError("--cpu %d is not in the allowed CPU list %s" % (cpu, cpus))
    pmin = os.sched_get_priority_min(os.SCHED_FIFO)
    pmax = os.sched_get_priority_max(os.SCHED_FIFO)
    span = pmax - pmin
    low, med, high = pmin + span // 10, pmin + span // 5, pmin + (3 * span) // 10
    if not low < med < high:
        raise Unavailable("SCHED_FIFO range %d..%d too small for three priorities" % (pmin, pmax))
    try:
        os.sched_setscheduler(0, os.SCHED_FIFO, os.sched_param(low))
        os.sched_setscheduler(0, os.SCHED_OTHER, os.sched_param(0))
    except PermissionError as exc:
        raise Unavailable("SCHED_FIFO not permitted for this user (%s); run as root or raise "
                          "RLIMIT_RTPRIO" % clean(exc))
    out("pi_cpu", cpu)
    out("pi_cpu_source", "cli" if args.cpu is not None else "highest allowed CPU of %s" % cpus)
    out("pi_fifo_range", "%d..%d" % (pmin, pmax))
    out("pi_prio_low_med_high", "%d,%d,%d" % (low, med, high))
    out("pi_rt_runtime_us", proc_text("/proc/sys/kernel/sched_rt_runtime_us").strip())
    shm = Shm(4096)
    word, addr = shm.u32(1)
    shm.u32(15)
    flags, _ = shm.u64(16)
    rec, _ = shm.u64(24)
    hold_ns = args.hold_ms * 1000000
    bound_ns = args.wait_bound_ms * 1000000
    hog_ns = args.hog_max_ms * 1000000
    pids = []
    try:
        holder = child_run(pi_holder, cpu, low, word, addr, flags, rec, hold_ns, hog_ns)
        pids.append(holder)
        t = now_ns() + 2 * 1000000000
        while flags[0] == 0 and now_ns() < t:
            time.sleep(0.005)
        lock_ret = ctypes.c_int64(rec[0]).value
        checks.add("pi_lock_owner_tid", flags[0] == 1 and (rec[2] & FUTEX_TID_MASK) == holder,
                   "FUTEX_LOCK_PI=0 word_tid=%d" % holder,
                   "ret=%d errno=%s word=0x%x" % (lock_ret, errname(int(rec[1])), rec[2]))
        if flags[0] != 1:
            raise RuntimeError("holder did not take the PI lock")
        checks.add("pi_self_relock_edeadlk", rec[3] == errno.EDEADLK, "EDEADLK",
                   errname(int(rec[3])))
        ret, err = futex(addr, FUTEX_UNLOCK_PI, 0)
        checks.add("pi_foreign_unlock_eperm", ret < 0 and err == errno.EPERM, "EPERM",
                   "ret=%d errno=%s" % (ret, errname(err)))
        ret, err = futex(addr, FUTEX_TRYLOCK_PI, 0)
        checks.add("pi_trylock_held_ewouldblock", ret < 0 and err in (errno.EAGAIN, errno.EWOULDBLOCK),
                   "EWOULDBLOCK", "ret=%d errno=%s" % (ret, errname(err)))
        base_sched, base_stat = read_prio(holder)
        out("pi_holder_base_prio", "sched=%s stat=%s" % (base_sched, base_stat))
        hog = child_run(pi_hog, cpu, med, flags, hog_ns)
        pids.append(hog)
        t = now_ns() + 2 * 1000000000
        while flags[3] == 0 and now_ns() < t:
            time.sleep(0.005)
        time.sleep(0.02)
        c1 = int(flags[4])
        time.sleep(0.2)
        c2 = int(flags[4])
        starved_sched, starved_stat = read_prio(holder)
        checks.add("pi_inversion_established", flags[3] == 1 and c2 == c1,
                   "medium_hog_running holder_progress=0",
                   "hog_state=%d holder_progress=%d" % (flags[3], c2 - c1))
        waiter = child_run(pi_waiter, cpu, high, word, addr, flags, rec)
        pids.append(waiter)
        samples = []
        t_start = now_ns()
        while flags[7] != 2 and now_ns() - t_start < bound_ns:
            if flags[7] == 1 and flags[1] == 1 and not flags[2]:
                sp, st = read_prio(holder)
                if sp is not None:
                    samples.append((sp, st))
            time.sleep(0.005)
        acquired = flags[7] == 2
        if not acquired:
            task_diag(waiter, "pi_waiter")
            task_diag(holder, "pi_holder")
        flags[5] = 1                             # stop the hog
        status = reap(pids, now_ns() + 3 * 1000000000)
        kill_all([p for p in pids if status.get(p) is None])
        exp_sched = MAX_RT_PRIO - 1 - high
        exp_stat = -1 - high
        base_exp_sched = MAX_RT_PRIO - 1 - low
        self_sched = int(rec[4])
        self_stat = int(rec[5]) - 1000
        boosted = [s for s in samples if s[0] == exp_sched]
        out("pi_expected_boost_prio", "sched=%d stat=%d" % (exp_sched, exp_stat))
        out("pi_starved_prio", "sched=%s stat=%s" % (starved_sched, starved_stat))
        out("pi_observer_samples", "%d boosted=%d values=%s" % (
            len(samples), len(boosted), ",".join(sorted(set(str(s[0]) for s in samples))) or "none"))
        checks.add("pi_holder_base_before_boost", base_sched == base_exp_sched and
                   starved_sched == base_exp_sched,
                   "prio=%d(SCHED_FIFO_%d)" % (base_exp_sched, low),
                   "before_hog=%s under_hog=%s" % (base_sched, starved_sched))
        checks.add("pi_holder_boosted", self_sched == exp_sched and self_stat == exp_stat,
                   "holder_prio=%d stat=%d(waiter_SCHED_FIFO_%d)" % (exp_sched, exp_stat, high),
                   "holder_self sched=%d stat=%d observer_boosted_samples=%d/%d" % (
                       self_sched, self_stat, len(boosted), len(samples)))
        wait_ns = int(rec[10])
        checks.add("pi_waiter_acquired_in_bound", acquired and rec[11] == 0 and wait_ns <= bound_ns,
                   "acquired<=%dms(hold %dms + generic slack)" % (args.wait_bound_ms, args.hold_ms),
                   "acquired=%s wait_ms=%.3f errno=%s" % (acquired, wait_ns / 1e6, errname(int(rec[11]))))
        checks.add("pi_ownership_transfer", acquired and (rec[12] & FUTEX_TID_MASK) == rec[13],
                   "word_tid=waiter(%d)" % waiter, "word=0x%x" % rec[12])
        checks.add("pi_unlocks_clean", rec[6] == 0 and rec[14] == 0 and (rec[15] & FUTEX_TID_MASK) == 0,
                   "UNLOCK_PI=0 word_tid=0",
                   "holder_unlock=%s waiter_unlock=%s word=0x%x" % (
                       errname(int(rec[6])), errname(int(rec[14])), rec[15]))
        checks.add("pi_holder_deboosted", int(rec[7]) == base_exp_sched,
                   "prio=%d after unlock" % base_exp_sched, "prio=%d" % int(rec[7]))
        out("pi_hog_spins", int(flags[6]))
        out("pi_children", " ".join("%d:%s" % (p, exit_text(status.get(p))) for p in pids))
    finally:
        flags[5] = 1
        kill_all([p for p in pids if _alive(p)])
    return checks


def _alive(pid):
    try:
        done, status = os.waitpid(pid, os.WNOHANG)
        if done:
            note_crash(pid, status)
        return done == 0
    except ChildProcessError:
        return False


# ---------------------------------------------------------------- file locks
def flock_struct(ltype, start, length, pid=0):
    return struct.pack(FLOCK_FMT, ltype, os.SEEK_SET, start, length, pid)


def flock_unpack(data):
    ltype, _, start, length, pid = struct.unpack(FLOCK_FMT, data)
    return ltype, start, length, pid


def setlk(fd, kind, ltype, start, length, wait=False):
    """Return 0 or the errno of a POSIX ("posix") or OFD ("ofd") lock request."""
    if kind == "posix":
        cmd = fcntl.F_SETLKW if wait else fcntl.F_SETLK
    else:
        cmd = F_OFD_SETLKW if wait else F_OFD_SETLK
    try:
        fcntl.fcntl(fd, cmd, flock_struct(ltype, start, length))
        return 0
    except OSError as exc:
        return exc.errno


def getlk(fd, kind, ltype, start, length):
    cmd = fcntl.F_GETLK if kind == "posix" else F_OFD_GETLK
    return flock_unpack(fcntl.fcntl(fd, cmd, flock_struct(ltype, start, length)))


def do_flock(fd, op):
    try:
        fcntl.flock(fd, op)
        return 0
    except OSError as exc:
        return exc.errno


def lock_any(fd, kind, ltype, start=0, length=0, wait=True):
    if kind == "flock":
        op = fcntl.LOCK_EX if ltype == fcntl.F_WRLCK else fcntl.LOCK_SH
        if ltype == fcntl.F_UNLCK:
            op = fcntl.LOCK_UN
        return do_flock(fd, op if wait else op | fcntl.LOCK_NB)
    return setlk(fd, kind, ltype, start, length, wait)


def counter_worker(path, kind, iterations, slot):
    fd = os.open(path, os.O_RDWR)
    for _ in range(iterations):
        err = lock_any(fd, kind, fcntl.F_WRLCK, 0, 8)
        if err:
            slot[1] += 1
            slot[2] = err
            continue
        value = struct.unpack("<Q", os.pread(fd, 8, 0))[0]
        os.pwrite(fd, struct.pack("<Q", value + 1), 0)
        lock_any(fd, kind, fcntl.F_UNLCK, 0, 8)
        slot[0] += 1
    os.close(fd)
    return 0


def counter_round(path, kinds, workers, iterations, timeout_s, checks, name):
    with open(path, "wb") as f:
        f.write(struct.pack("<Q", 0))
    shm = Shm(4096 + workers * 32)
    slots_arr, _ = shm.u64(workers * 4)
    pids = []
    for i in range(workers):
        slot = (ctypes.c_uint64 * 4).from_address(ctypes.addressof(slots_arr) + i * 32)
        pids.append(child_run(counter_worker, path, kinds[i % len(kinds)], iterations, slot))
    start = now_ns()
    status = reap(pids, start + int(timeout_s * 1e9))
    elapsed = (now_ns() - start) / 1e6
    hung = [p for p in pids if status.get(p) is None]
    for p in hung:
        task_diag(p, "%s_hung" % name)
    kill_all(hung)
    with open(path, "rb") as f:
        value = struct.unpack("<Q", f.read(8))[0]
    errs = sum(int(slots_arr[i * 4 + 1]) for i in range(workers))
    expected = workers * iterations
    out("%s_elapsed_ms" % name, "%.1f" % elapsed)
    return checks.add(name, value == expected and not hung and errs == 0,
                      "file_counter=%d(%dx%d %s)" % (expected, workers, iterations, "+".join(kinds)),
                      "file_counter=%d lock_errors=%d hung=%d" % (value, errs, len(hung)))


def hold_child(path, kind, ltype, start, length, ready_fd, release_fd, extra=""):
    """Take one lock, report over ready_fd, hold until release_fd closes."""
    fd = os.open(path, os.O_RDWR)
    err = lock_any(fd, kind, ltype, start, length, wait=False)
    if not err and extra == "close_other":
        other = os.open(path, os.O_RDONLY)
        os.close(other)             # POSIX: drops this process's locks; OFD: keeps
    os.write(ready_fd, ("%d\n" % err).encode())
    if extra == "exit":
        return 0                    # exit holding the lock
    select.select([release_fd], [], [], 30)
    return 0


def start_holder(path, kind, ltype, start, length, extra=""):
    rd, wr = os.pipe()
    rel_r, rel_w = os.pipe()
    pid = os.fork()
    if pid == 0:
        os.close(rd)
        os.close(rel_w)
        code = 2
        try:
            code = hold_child(path, kind, ltype, start, length, wr, rel_r, extra)
        finally:
            os._exit(code)
    os.close(wr)
    os.close(rel_r)
    ready, _, _ = select.select([rd], [], [], 5)
    err = int(os.read(rd, 32).decode().strip() or "-1") if ready else -1
    os.close(rd)
    return pid, rel_w, err


def stop_holder(pid, rel_w, kill=False):
    if kill:
        os.kill(pid, signal.SIGKILL)
    try:
        os.close(rel_w)
    except OSError:
        pass
    _, status = os.waitpid(pid, 0)
    note_crash(pid, status)
    return status


def proc_locks_lines(inode):
    lines = []
    for line in proc_text("/proc/locks").splitlines():
        fields = line.split()
        if len(fields) >= 6 and any(f.endswith(":%d" % inode) for f in fields):
            lines.append(line.strip())
    return lines


def proc_locks_has(inode, kind, ltype, pid, start=None, end=None):
    want = {"posix": "POSIX", "ofd": "OFDLCK", "flock": "FLOCK"}[kind]
    for line in proc_locks_lines(inode):
        fields = line.split()
        if "->" in fields:
            continue
        try:
            i = fields.index(want)
        except ValueError:
            continue
        rest = fields[i + 1:]
        if len(rest) < 6 or rest[1] != ltype or rest[2] != str(pid):
            continue
        if start is not None and (rest[4] != str(start) or rest[5] != str(end)):
            continue
        return line
    return ""


def release_wait(fd, kind, bound_s):
    """Poll for the lock after the holder ended; return (errno, ms)."""
    t0 = now_ns()
    while True:
        err = lock_any(fd, kind, fcntl.F_WRLCK, 0, 100, wait=False)
        if err == 0 or now_ns() - t0 > bound_s * 1e9:
            lock_any(fd, kind, fcntl.F_UNLCK, 0, 100, wait=False)
            return err, (now_ns() - t0) / 1e6
        time.sleep(0.005)


def deadlock_child(path, first, second, ready_fd, go_fd, res_fd):
    fd = os.open(path, os.O_RDWR)
    err = setlk(fd, "posix", fcntl.F_WRLCK, first, 1)
    os.write(ready_fd, ("%d\n" % err).encode())
    select.select([go_fd], [], [], 30)
    os.read(go_fd, 1)
    signal.alarm(10)                # a missed deadlock becomes EINTR, not a hang
    t0 = now_ns()
    err = setlk(fd, "posix", fcntl.F_WRLCK, second, 1, wait=True)
    signal.alarm(0)
    os.write(res_fd, ("%d %d\n" % (err, (now_ns() - t0) // 1000)).encode())
    select.select([go_fd], [], [], 30)
    return 0


def cmd_filelocks_checks(args, checks):
    tas_funcs()
    os.makedirs(args.dir, exist_ok=True)
    path = os.path.join(args.dir, "locks.dat")
    with open(path, "wb") as f:
        f.write(b"\0" * 4096)
    inode = os.stat(path).st_ino
    ofd_ok = struct.calcsize("l") == 8
    out("filelocks_file", path)
    out("filelocks_inode", inode)
    out("filelocks_ofd", "yes" if ofd_ok else "no: OFD struct layout is LP64-only in this client")
    kinds = ["posix", "flock", "ofd"] if ofd_ok else ["posix", "flock"]
    cpath = os.path.join(args.dir, "counter.dat")
    for kind in kinds:
        counter_round(cpath, [kind], args.workers, args.iterations, args.timeout,
                      checks, "%s_counter" % kind)
    if ofd_ok:
        counter_round(cpath, ["posix", "ofd"], args.workers, args.iterations, args.timeout,
                      checks, "posix_ofd_mixed_counter")
    fd = os.open(path, os.O_RDWR)
    try:
        # Overlapping ranges, GETLK reporting and /proc/locks, POSIX and OFD.
        for kind in [k for k in kinds if k != "flock"]:
            pid, rel, err = start_holder(path, kind, fcntl.F_WRLCK, 0, 100)
            try:
                overlap = setlk(fd, kind, fcntl.F_WRLCK, 50, 100)
                adjacent = setlk(fd, kind, fcntl.F_WRLCK, 100, 100)
                setlk(fd, kind, fcntl.F_UNLCK, 100, 100)
                shared = setlk(fd, kind, fcntl.F_RDLCK, 60, 10)
                ltype, start, length, lpid = getlk(fd, kind, fcntl.F_WRLCK, 50, 100)
                want_pid = pid if kind == "posix" else -1
                entry = proc_locks_has(inode, kind, "WRITE", want_pid, 0, 99)
            finally:
                stop_holder(pid, rel)
            checks.add("%s_range_conflict" % kind, err == 0 and overlap in (errno.EAGAIN, errno.EACCES)
                       and shared in (errno.EAGAIN, errno.EACCES),
                       "holder[0,100)=0 write[50,150)=EAGAIN read[60,70)=EAGAIN",
                       "holder=%s write=%s read=%s" % (errname(err), errname(overlap), errname(shared)))
            checks.add("%s_range_adjacent" % kind, adjacent == 0, "write[100,200)=0",
                       errname(adjacent))
            checks.add("%s_getlk_reports_holder" % kind, ltype == fcntl.F_WRLCK and start == 0 and
                       length == 100 and lpid == want_pid,
                       "F_WRLCK start=0 len=100 pid=%d" % want_pid,
                       "type=%d start=%d len=%d pid=%d" % (ltype, start, length, lpid))
            checks.add("%s_proc_locks" % kind, bool(entry),
                       "/proc/locks %s WRITE pid=%d inode=%d 0 99" % (kind, want_pid, inode),
                       entry or "; ".join(proc_locks_lines(inode)) or "no line for the inode")
        # Shared versus exclusive.
        for kind in kinds:
            pid, rel, err = start_holder(path, kind, fcntl.F_RDLCK, 0, 100)
            try:
                pid2, rel2, err2 = start_holder(path, kind, fcntl.F_RDLCK, 0, 100)
                stop_holder(pid2, rel2)
                excl = lock_any(fd, kind, fcntl.F_WRLCK, 0, 100, wait=False)
                want_pid = -1 if kind == "ofd" else pid
                entry = proc_locks_has(inode, kind, "READ", want_pid)
            finally:
                stop_holder(pid, rel)
            checks.add("%s_shared_vs_exclusive" % kind, err == 0 and err2 == 0 and
                       excl in (errno.EAGAIN, errno.EACCES, errno.EWOULDBLOCK) and bool(entry),
                       "read+read=0 write=EAGAIN /proc/locks READ",
                       "read1=%s read2=%s write=%s proc_locks=%s" % (
                           errname(err), errname(err2), errname(excl), entry or "missing"))
        # flock and POSIX locks are independent lists (flc_flock, flc_posix).
        pid, rel, err = start_holder(path, "flock", fcntl.F_WRLCK, 0, 0)
        try:
            posix = setlk(fd, "posix", fcntl.F_WRLCK, 0, 100)
            setlk(fd, "posix", fcntl.F_UNLCK, 0, 100)
        finally:
            stop_holder(pid, rel)
        checks.add("flock_posix_independent", err == 0 and posix == 0,
                   "posix write=0 while another process holds flock LOCK_EX",
                   "flock=%s posix=%s" % (errname(err), errname(posix)))
        # Release when the holder exits or is killed.
        for kind in kinds:
            for how in ("exit", "kill"):
                pid, rel, err = start_holder(path, kind, fcntl.F_WRLCK, 0, 100,
                                             "exit" if how == "exit" else "")
                if how == "kill":
                    held = lock_any(fd, kind, fcntl.F_WRLCK, 0, 100, wait=False)
                    status = stop_holder(pid, rel, kill=True)
                else:
                    status = stop_holder(pid, rel)
                    held = None             # the holder exits right after locking
                got, ms = release_wait(fd, kind, 2)
                checks.add("%s_release_on_%s" % (kind, how), err == 0 and held != 0 and got == 0,
                           "lock free after holder %s" % how,
                           "holder=%s held_while_alive=%s after=%s in %.1fms %s" % (
                               errname(err), "n/a" if held is None else errname(held), errname(got),
                               ms, exit_text(status)))
        # Closing any descriptor drops POSIX locks (locks_remove_posix), not OFD.
        for kind in [k for k in kinds if k != "flock"]:
            pid, rel, err = start_holder(path, kind, fcntl.F_WRLCK, 0, 100, "close_other")
            try:
                probe = setlk(fd, kind, fcntl.F_WRLCK, 0, 100)
                setlk(fd, kind, fcntl.F_UNLCK, 0, 100)
            finally:
                stop_holder(pid, rel)
            want = 0 if kind == "posix" else errno.EAGAIN
            checks.add("%s_close_other_fd" % kind, err == 0 and
                       (probe == 0 if kind == "posix" else probe in (errno.EAGAIN, errno.EACCES)),
                       "lock %s after the holder closed another fd" % (
                           "dropped" if kind == "posix" else "kept"),
                       "probe=%s(want %s)" % (errname(probe), errname(want)))
    finally:
        os.close(fd)
    deadlock_check(path, inode, checks)


def deadlock_check(path, inode, checks):
    """A waits for B's byte, then B asks for A's byte: fs/locks.c
    posix_locks_deadlock() must refuse B with EDEADLK."""
    pipes = [os.pipe() for _ in range(6)]
    (ra, wa), (ga_r, ga_w), (resa_r, resa_w), (rb, wb), (gb_r, gb_w), (resb_r, resb_w) = pipes
    a = child_run(deadlock_child, path, 0, 1, wa, ga_r, resa_w)
    b = child_run(deadlock_child, path, 1, 0, wb, gb_r, resb_w)
    blocked_line = ""
    res_a = res_b = ""
    try:
        errs = []
        for r in (ra, rb):
            ready, _, _ = select.select([r], [], [], 5)
            errs.append(os.read(r, 32).decode().strip() if ready else "timeout")
        os.write(ga_w, b"g")                    # A blocks on byte 1
        t0 = now_ns()
        while now_ns() - t0 < 3e9 and not blocked_line:
            for line in proc_locks_lines(inode):
                if "->" in line.split() and " %d " % a in " %s " % line:
                    blocked_line = line
            time.sleep(0.01)
        held_lines = proc_locks_lines(inode)
        os.write(gb_w, b"g")                    # B asks for byte 0: cycle
        ready, _, _ = select.select([resb_r], [], [], 15)
        res_b = os.read(resb_r, 64).decode().strip() if ready else "timeout"
        os.write(gb_w, b"x")                    # B exits, A gets byte 1
        ready, _, _ = select.select([resa_r], [], [], 15)
        res_a = os.read(resa_r, 64).decode().strip() if ready else "timeout"
        os.write(ga_w, b"x")
    finally:
        status = reap([a, b], now_ns() + 3e9)
        kill_all([p for p in (a, b) if status.get(p) is None])
        for r, w in pipes:
            for x in (r, w):
                try:
                    os.close(x)
                except OSError:
                    pass
    for line in held_lines:
        out("deadlock_proc_locks", clean(line))
    b_err = res_b.split()[0] if res_b and res_b != "timeout" else res_b
    a_err = res_a.split()[0] if res_a and res_a != "timeout" else res_a
    checks.add("posix_deadlock_setup", errs == ["0", "0"] and bool(blocked_line),
               "A holds byte0, B holds byte1, /proc/locks shows A blocked (->)",
               "a=%s b=%s blocked=%s" % (errs[0], errs[1], blocked_line or "not seen"))
    checks.add("posix_deadlock_edeadlk", b_err == str(errno.EDEADLK),
               "B F_SETLKW byte0=EDEADLK(posix_locks_deadlock)",
               "B=%s(%s) us=%s" % (b_err, errname(int(b_err)) if b_err.lstrip("-").isdigit() else b_err,
                                   res_b.split()[1] if len(res_b.split()) > 1 else "-"))
    checks.add("posix_deadlock_resolves", a_err == "0", "A gets byte1 after B exits",
               "A=%s" % a_err)


# --------------------------------------------------------------- kernel paths
def beat(slots, idx, field=0):
    slots[idx * 4 + field] += 1


def fs_worker(base, wid, files, run_until, slots, idx):
    """Own files w<wid>_<k> in a/; rename, link, cross-dir rename, unlink
    and atomic replace must leave exactly one copy with the latest data."""
    a = os.path.join(base, "a")
    b = os.path.join(base, "b")
    gen = [0] * files
    bad = []

    def name(d, k, sfx=""):
        return os.path.join(d, "w%d_%d%s" % (wid, k, sfx))

    def write(path, k):
        with open(path, "w") as f:
            f.write("w%d k%d gen%d\n" % (wid, k, gen[k]))

    for k in range(files):
        write(name(a, k), k)
    cycle = 0
    while now_ns() < run_until:
        k = cycle % files
        try:
            os.rename(name(a, k), name(a, k, ".tmp"))          # same directory
            os.link(name(a, k, ".tmp"), name(b, k, ".lnk"))     # i_rwsem of b
            os.rename(name(b, k, ".lnk"), name(a, k))           # cross directory
            os.unlink(name(a, k, ".tmp"))
            if cycle % 4 == 3:
                gen[k] += 1
                write(name(a, k, ".new"), k)
                os.rename(name(a, k, ".new"), name(a, k))       # atomic replace
            st = os.stat(name(a, k))
            with open(name(a, k)) as f:
                data = f.read()
            if st.st_nlink != 1 or data != "w%d k%d gen%d\n" % (wid, k, gen[k]):
                bad.append("k%d nlink=%d data=%s" % (k, st.st_nlink, clean(data)))
            if cycle % 16 == 0:
                os.listdir(a)
        except OSError as exc:
            bad.append("k%d %s" % (k, clean(exc)))
        cycle += 1
        slots[idx * 4] = cycle
        if len(bad) > 20:
            break
    mine_a = sorted(n for n in os.listdir(a) if n.startswith("w%d_" % wid))
    mine_b = sorted(n for n in os.listdir(b) if n.startswith("w%d_" % wid))
    want = sorted("w%d_%d" % (wid, k) for k in range(files))
    if mine_a != want or mine_b:
        bad.append("set a=%s b=%s" % (",".join(mine_a), ",".join(mine_b)))
    for k in range(files):
        try:
            with open(name(a, k)) as f:
                if f.read() != "w%d k%d gen%d\n" % (wid, k, gen[k]):
                    bad.append("final k%d data" % k)
        except OSError as exc:
            bad.append("final k%d %s" % (k, clean(exc)))
    slots[idx * 4 + 1] = len(bad)
    if bad:
        sys.stdout.write("fs_worker%d_errors %s\n" % (wid, " | ".join(bad[:5])))
    slots[idx * 4 + 3] = 1
    return 0


def mm_thread(lib, pages, psize, tid, run_until, stats, lock):
    length = pages * psize
    ref = ctypes.create_string_buffer(length)
    zero = ctypes.create_string_buffer(length)
    it = 0
    while now_ns() < run_until:
        pattern = ((tid * 31 + it) & 0xFE) | 1
        addr = lib.mmap(None, length, PROT_RW, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0)
        if addr is None or addr == ctypes.c_void_p(-1).value:
            with lock:
                stats["errors"].append("mmap %s" % errname(ctypes.get_errno()))
            break
        lib.memset(addr, pattern, length)                  # page faults, GIL released
        ctypes.memset(ref, pattern, length)
        if lib.memcmp(addr, ref, length) != 0:
            with lock:
                stats["errors"].append("t%d it%d data mismatch" % (tid, it))
        lib.madvise(addr, length, MADV_DONTNEED)
        if lib.memcmp(addr, zero, length) != 0:           # refaulted zero pages
            with lock:
                stats["errors"].append("t%d it%d not zero after MADV_DONTNEED" % (tid, it))
        lib.munmap(addr, length)
        it += 1
        with lock:
            stats["iters"] += 1


def maps_thread(run_until, stats, lock):
    while now_ns() < run_until:
        with open("/proc/self/maps") as f:
            n = len(f.read().splitlines())
        with lock:
            stats["maps_reads"] += 1
            if n == 0:
                stats["errors"].append("empty /proc/self/maps")
        time.sleep(0.001)


def mm_worker(threads, pages, run_until, slots, idx):
    lib = libc()
    psize = os.sysconf("SC_PAGE_SIZE")
    stats = {"iters": 0, "maps_reads": 0, "errors": []}
    lock = threading.Lock()
    pool = [threading.Thread(target=mm_thread, args=(lib, pages, psize, t, run_until, stats, lock))
            for t in range(threads)]
    pool.append(threading.Thread(target=maps_thread, args=(run_until, stats, lock)))
    for t in pool:
        t.start()
    while any(t.is_alive() for t in pool):
        slots[idx * 4] = stats["iters"]
        time.sleep(0.05)
    for t in pool:
        t.join()
    slots[idx * 4] = stats["iters"]
    slots[idx * 4 + 1] = len(stats["errors"])
    slots[idx * 4 + 2] = stats["maps_reads"]
    if stats["errors"]:
        sys.stdout.write("mm_worker%d_errors %s\n" % (idx, " | ".join(stats["errors"][:5])))
    slots[idx * 4 + 3] = 1
    return 0


def read_exact(fd, n, timeout_s):
    buf = b""
    t0 = now_ns()
    while len(buf) < n:
        left = timeout_s - (now_ns() - t0) / 1e9
        if left <= 0:
            return None
        ready, _, _ = select.select([fd], [], [], left)
        if not ready:
            return None
        chunk = os.read(fd, n - len(buf))
        if not chunk:
            return None
        buf += chunk
    return buf


def pingpong_worker(run_until, slots, idx):
    """Parent and child bounce sequence-numbered 64-byte messages over two
    pipes; each side verifies every byte."""
    p2c_r, p2c_w = os.pipe()
    c2p_r, c2p_w = os.pipe()
    pid = os.fork()
    if pid == 0:
        os.close(p2c_w)
        os.close(c2p_r)
        code = 0
        while True:
            msg = read_exact(p2c_r, 64, 10)
            if msg is None:
                code = 1
                break
            seq = struct.unpack("<Q", msg[:8])[0]
            if seq == 0xFFFFFFFFFFFFFFFF:
                break
            if msg[8:] != bytes((seq + i) & 0xFF for i in range(56)):
                code = 3
                break
            os.write(c2p_w, struct.pack("<Q", seq + 1) + msg[8:])
        os._exit(code)
    os.close(p2c_r)
    os.close(c2p_w)
    seq = 0
    bad = []
    while now_ns() < run_until:
        body = bytes((seq + i) & 0xFF for i in range(56))
        os.write(p2c_w, struct.pack("<Q", seq) + body)
        reply = read_exact(c2p_r, 64, 10)
        if reply is None:
            bad.append("no reply to seq %d in 10 s" % seq)
            break
        if struct.unpack("<Q", reply[:8])[0] != seq + 1 or reply[8:] != body:
            bad.append("corrupt reply to seq %d" % seq)
            break
        seq += 1
        slots[idx * 4] = seq
    os.write(p2c_w, struct.pack("<Q", 0xFFFFFFFFFFFFFFFF) + b"\0" * 56)
    _, status = os.waitpid(pid, 0)
    note_crash(pid, status)
    if status != 0:
        bad.append("echo child ended %s" % exit_text(status))
    slots[idx * 4 + 1] = len(bad)
    if bad:
        sys.stdout.write("pipe_pair%d_errors %s\n" % (idx, " | ".join(bad)))
    slots[idx * 4 + 3] = 1
    return 0


def pipe_fanin_worker(writers, run_until, slots, idx):
    """Writers send PIPE_BUF-sized records into one pipe; writes of at most
    PIPE_BUF bytes are atomic (pipe(7)), so every record arrives whole and in
    per-writer order."""
    r, w = os.pipe()
    rec = os.fpathconf(r, "PC_PIPE_BUF")
    kids = []
    for wid in range(writers):
        pid = os.fork()
        if pid == 0:
            os.close(r)
            seq = 0
            while now_ns() < run_until:
                head = struct.pack("<II", wid, seq)
                os.write(w, head + bytes([(wid + seq) & 0xFF]) * (rec - 8))
                seq += 1
            os.write(w, struct.pack("<II", wid, 0xFFFFFFFF) + b"\0" * (rec - 8))
            os._exit(0)
        kids.append(pid)
    os.close(w)
    nxt = [0] * writers
    ended = 0
    bad = []
    count = 0
    while ended < writers:
        data = read_exact(r, rec, 15)
        if data is None:
            bad.append("reader stalled 15 s, %d writers open" % (writers - ended))
            break
        wid, seq = struct.unpack("<II", data[:8])
        if wid >= writers:
            bad.append("bad writer id %d" % wid)
            break
        if seq == 0xFFFFFFFF:
            ended += 1
            continue
        if seq != nxt[wid] or data[8:] != bytes([(wid + seq) & 0xFF]) * (rec - 8):
            bad.append("writer %d record %d interleaved or out of order (want %d)" % (wid, seq, nxt[wid]))
            break
        nxt[wid] += 1
        count += 1
        slots[idx * 4] = count
    os.close(r)
    kill_all(kids)
    slots[idx * 4 + 1] = len(bad)
    slots[idx * 4 + 2] = rec
    if bad:
        sys.stdout.write("pipe_fanin_errors %s\n" % " | ".join(bad))
    slots[idx * 4 + 3] = 1
    return 0


def cmd_paths(args, checks):
    if threading is None:
        raise Unavailable("python3 threading module is not importable")
    libc()
    base = args.dir
    for d in ("a", "b"):
        os.makedirs(os.path.join(base, d), exist_ok=True)
    groups = []
    for i in range(args.fs_workers):
        groups.append(("fs%d" % i, fs_worker, (base, i, args.files)))
    for i in range(args.mm_procs):
        groups.append(("mm%d" % i, mm_worker, (args.mm_threads, args.pages)))
    for i in range(args.pipe_pairs):
        groups.append(("pipe_pair%d" % i, pingpong_worker, ()))
    if args.pipe_writers:
        groups.append(("pipe_fanin", pipe_fanin_worker, (args.pipe_writers,)))
    shm = Shm(4096 + len(groups) * 32)
    slots, _ = shm.u64(len(groups) * 4)
    start = now_ns()
    run_until = start + int(args.seconds * 1e9)
    out("paths_groups", " ".join(g[0] for g in groups))
    out("paths_page_size", os.sysconf("SC_PAGE_SIZE"))
    pids = []
    for idx, (_, func, fargs) in enumerate(groups):
        pids.append(child_run(func, *(fargs + (run_until, slots, idx))))
    stall_ns = args.stall_s * 1e9
    last = [0] * len(groups)
    last_t = [start] * len(groups)
    stalled = set()
    deadline = run_until + int(args.grace_s * 1e9)
    while now_ns() < deadline:
        t = now_ns()
        if all(slots[i * 4 + 3] for i in range(len(groups))):
            break
        for i in range(len(groups)):
            if slots[i * 4 + 3]:
                continue
            if slots[i * 4] != last[i]:
                last[i] = slots[i * 4]
                last_t[i] = t
            elif t < run_until and t - last_t[i] > stall_ns and i not in stalled:
                stalled.add(i)
                out("paths_stalled", "%s no progress for %.1fs" % (groups[i][0], (t - last_t[i]) / 1e9))
                task_diag(pids[i], groups[i][0])
        time.sleep(0.1)
    status = reap(pids, now_ns() + 3e9)
    for i, p in enumerate(pids):
        if status.get(p) is None:
            task_diag(p, "%s_unfinished" % groups[i][0])
    kill_all([p for p in pids if status.get(p) is None])
    for idx, (name, _, _) in enumerate(groups):
        ops = int(slots[idx * 4])
        errs = int(slots[idx * 4 + 1])
        done = bool(slots[idx * 4 + 3])
        extra = ""
        if name.startswith("mm"):
            extra = " maps_reads=%d" % slots[idx * 4 + 2]
        if name == "pipe_fanin":
            extra = " record_bytes=%d(PIPE_BUF)" % slots[idx * 4 + 2]
        checks.add("%s_invariant" % name, done and errs == 0 and ops > 0 and idx not in stalled,
                   "finished progress>0 invariant_errors=0 no_stall>%ds" % args.stall_s,
                   "finished=%s ops=%d errors=%d stalled=%s exit=%s%s" % (
                       done, ops, errs, idx in stalled, exit_text(status.get(pids[idx])), extra))
    out("paths_elapsed_ms", (now_ns() - start) // 1000000)


# ------------------------------------------------------------------------ KPI
def wake_latency(rounds, timeout_s):
    """A records t, sets the word and FUTEX_WAKEs B, which sleeps in
    FUTEX_WAIT; the latency is B's return time minus A's pre-wake time."""
    shm = Shm(4096 + (8 + rounds) * 8)
    word, addr = shm.u32(1)
    shm.u32(15)
    ack, ack_addr = shm.u32(1)
    shm.u32(15)
    data, _ = shm.u64(8 + rounds)

    def waiter():
        for i in range(rounds):
            data[1] = i + 1                      # about to wait on round i
            ret = -1                             # no sample unless woken from a sleep
            while word[0] == 0:
                ret, err = futex(addr, FUTEX_WAIT, 0)
                if ret != 0 and err not in (errno.EAGAIN, errno.EINTR):
                    data[3] += 1
                    return 1
            t = now_ns()
            data[8 + i] = t - data[0] if ret == 0 else 0
            word[0] = 0
            ack[0] = i + 1
            futex(ack_addr, FUTEX_WAKE, 1)
        return 0

    pid = child_run(waiter)
    lat = []
    not_slept = 0
    deadline = now_ns() + timeout_s * 1e9
    for i in range(rounds):
        while data[1] != i + 1 and now_ns() < deadline:
            pass
        time.sleep(0.0002)                       # let the waiter enter futex_wait
        data[0] = now_ns()
        word[0] = 1
        futex(addr, FUTEX_WAKE, 1)
        while ack[0] != i + 1 and now_ns() < deadline:
            futex(ack_addr, FUTEX_WAIT, i)
        if now_ns() >= deadline:
            break
    status = reap([pid], now_ns() + 2e9)
    kill_all([pid] if status.get(pid) is None else [])
    for i in range(rounds):
        if data[8 + i]:
            lat.append(int(data[8 + i]))
        else:
            not_slept += 1
    lat.sort()
    return lat, not_slept


def cmd_kpi(args, checks):
    tas_funcs()
    os.makedirs(args.dir, exist_ok=True)
    results = {"uncontended": [], "contended": [], "p50": [], "p99": []}
    for rep in range(args.repeats):
        r = run_mutex(1, 0, args.seconds, 60000, args.seconds + 30, 0, "", "kpi_unc%d" % rep, None)
        results["uncontended"].append(r["ops_per_s"])
        r = run_mutex(args.contenders, 0, args.seconds, 60000, args.seconds + 30, 0, "",
                      "kpi_con%d" % rep, None)
        results["contended"].append(r["ops_per_s"])
        lat, not_slept = wake_latency(args.wake_rounds, args.seconds + 30)
        p50 = percentile(lat, 50) / 1e3
        p99 = percentile(lat, 99) / 1e3
        results["p50"].append(p50)
        results["p99"].append(p99)
        out("kpi_rep%d" % rep, "uncontended_ops_s=%d contended_ops_s=%d wake_p50_us=%.1f wake_p99_us=%.1f "
            "wake_samples=%d not_slept=%d" % (results["uncontended"][-1], results["contended"][-1],
                                              p50, p99, len(lat), not_slept))
        if not lat:
            checks.add("kpi_rep%d_wake_samples" % rep, False, "wake_samples>0",
                       "wake_samples=0 not_slept=%d" % not_slept)
    for key in ("uncontended", "contended", "p50", "p99"):
        vals = sorted(results[key])
        out("kpi_%s_median" % key, percentile(vals, 50))
        out("kpi_%s_min" % key, vals[0])
        out("kpi_%s_max" % key, vals[-1])


# ---------------------------------------------------------------------- probe
def cmd_probe(args):
    out("python", sys.version.split()[0])
    out("machine", os.uname().machine)
    out("cpus_allowed", ",".join(str(c) for c in sorted(os.sched_getaffinity(0))))
    out("ctypes", "yes" if ctypes else "no")
    libc()
    out("sys_futex", sys_futex_nr())
    out("tas", tas_funcs()[2])
    probe_shm = Shm(4096)
    pword, paddr = probe_shm.u32(1)
    probe_mtx = FutexMutex(pword, paddr)
    out("tas_free_value", probe_mtx.free)
    shm = Shm(4096)
    word, addr = shm.u32(1)
    ret, err = futex(addr, FUTEX_WAKE, 1)
    out("futex_wake", "%d %s" % (ret, errname(err)))
    if ret < 0:
        raise Unavailable("FUTEX_WAKE on a shared word failed: %s" % errname(err))
    ret, err = futex(addr, FUTEX_WAIT, 1)       # value differs: EAGAIN at once
    out("futex_wait_mismatch", "%d %s" % (ret, errname(err)))
    ret, err = futex(addr, FUTEX_TRYLOCK_PI, 0)
    out("futex_pi", "yes" if ret == 0 else "no %s" % errname(err))
    if ret == 0:
        futex(addr, FUTEX_UNLOCK_PI, 0)
    out("fifo_range", "%d..%d" % (os.sched_get_priority_min(os.SCHED_FIFO),
                                  os.sched_get_priority_max(os.SCHED_FIFO)))
    out("page_size", os.sysconf("SC_PAGE_SIZE"))


def positive(text):
    value = int(text)
    if value < 1:
        raise argparse.ArgumentTypeError("must be at least 1")
    return value


def nonneg(text):
    value = int(text)
    if value < 0:
        raise argparse.ArgumentTypeError("must be at least 0")
    return value


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    sub = parser.add_subparsers(dest="cmd")
    sub.add_parser("probe")
    p = sub.add_parser("mutex")
    p.add_argument("--workers", type=positive, required=True)
    p.add_argument("--iterations", type=positive, default=None)
    p.add_argument("--seconds", type=positive, default=None,
                   help="run for this long instead of --iterations; the counter must equal the rounds done")
    p.add_argument("--wait-bound-ms", type=positive, required=True)
    p.add_argument("--timeout", type=positive, required=True)
    p.add_argument("--yield-every", type=nonneg, default=97)
    p.add_argument("--dir", required=True)
    p.add_argument("--label", default="mutex")
    p = sub.add_parser("pi")
    p.add_argument("--cpu", type=nonneg, default=None)
    p.add_argument("--hold-ms", type=positive, required=True)
    p.add_argument("--wait-bound-ms", type=positive, required=True)
    p.add_argument("--hog-max-ms", type=positive, required=True)
    p = sub.add_parser("filelocks")
    p.add_argument("--dir", required=True)
    p.add_argument("--workers", type=positive, required=True)
    p.add_argument("--iterations", type=positive, required=True)
    p.add_argument("--timeout", type=positive, required=True)
    p = sub.add_parser("paths")
    p.add_argument("--dir", required=True)
    p.add_argument("--seconds", type=positive, required=True)
    p.add_argument("--fs-workers", type=nonneg, required=True)
    p.add_argument("--files", type=positive, default=8)
    p.add_argument("--mm-procs", type=nonneg, required=True)
    p.add_argument("--mm-threads", type=positive, required=True)
    p.add_argument("--pages", type=positive, default=64)
    p.add_argument("--pipe-pairs", type=nonneg, required=True)
    p.add_argument("--pipe-writers", type=nonneg, required=True)
    p.add_argument("--stall-s", type=positive, default=20)
    p.add_argument("--grace-s", type=positive, default=30)
    p = sub.add_parser("kpi")
    p.add_argument("--dir", required=True)
    p.add_argument("--seconds", type=positive, required=True)
    p.add_argument("--repeats", type=positive, required=True)
    p.add_argument("--contenders", type=positive, required=True)
    p.add_argument("--wake-rounds", type=positive, required=True)
    args = parser.parse_args(argv)
    out("client_pid", os.getpid())
    if not args.cmd:
        parser.print_help()
        return 2
    checks = Checks()
    try:
        if args.cmd == "probe":
            cmd_probe(args)
        elif args.cmd == "mutex":
            if (args.iterations is None) == (args.seconds is None):
                raise UsageError("mutex needs exactly one of --iterations and --seconds")
            os.makedirs(args.dir, exist_ok=True)
            run_mutex(args.workers, args.iterations or 0, args.seconds or 0, args.wait_bound_ms,
                      args.timeout, args.yield_every, args.dir, args.label, checks)
        elif args.cmd == "pi":
            checks = cmd_pi(args)
        elif args.cmd == "filelocks":
            cmd_filelocks_checks(args, checks)
        elif args.cmd == "paths":
            cmd_paths(args, checks)
        elif args.cmd == "kpi":
            cmd_kpi(args, checks)
    except Unavailable as exc:
        out("status", "UNAVAILABLE reason=%s" % clean(exc))
        return 3
    except UsageError as exc:
        out("status", "ERROR reason=%s" % clean(exc))
        return 2
    except Exception as exc:  # report the cause on stdout, children are reaped above
        out("status", "ERROR reason=%s" % clean(repr(exc)))
        return 2
    out("checks", "%d failed=%d" % (len(checks.names), checks.failed))
    if checks.failed:
        out("status", "FAIL")
        return 1
    out("status", "OK")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
