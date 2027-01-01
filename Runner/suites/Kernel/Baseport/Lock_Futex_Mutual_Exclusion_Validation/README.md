# Lock_Futex_Mutual_Exclusion_Validation

Validates futex-based mutual exclusion from user space. `2 x online CPUs`
worker processes (`--workers`) each run `--iterations` times:

    lock; read the shared counter; (sometimes sched_yield); write counter + 1; unlock

The lock is one 32-bit word in a `MAP_SHARED` mapping. Its fast path is an
atomic test-and-set (libc `pthread_spin_trylock` / `pthread_spin_unlock` on
that word, initialised with `pthread_spin_init`). A worker that finds it held
sleeps in `FUTEX_WAIT`, and every unlock calls `FUTEX_WAKE`
(`kernel/futex/waitwake.c`).

The run passes when:

- the counter equals workers x iterations, and no two workers held the lock
  at the same time (an owner word checked inside the critical section);
- no lock wait exceeded `--wait-bound-ms` (a generic bound, default 10 s);
- every waiter returned: a watchdog reports a worker that sleeps while the
  word is free, with its `/proc/<pid>/wchan` and stack, and the number of
  `FUTEX_WAIT` calls that returned 0 equals the number of waiters that
  `FUTEX_WAKE` dequeued (`__futex_wait` returns 0 only to a dequeued
  waiter);
- no futex call failed with an unexpected errno;
- the kernel log of the run carries no lock fault (hung task, lockup, RCU
  stall, spinlock, rwsem or lockdep report, BUG/WARNING in the lock code),
  as the annotated `scan_dmesg_errors` scan prints it.

## Images

The suites drive kernel code that every image builds (futexes, file locks,
VFS, memory management and pipes), so they run on Yocto base, overlay, debug
and RT images and on Debian, Ubuntu and CentOS alike. The only userspace
requirement is python3 with its ctypes module: on Yocto it comes with
`packagegroup-qcom-test-pkgs` (`python3-dbus`) in the multimedia images; on
the native distros the package provider installs `python3` when it is
missing. Without it the suite SKIPs and names the missing piece.

## Usage

    ./run.sh [--workers N|auto] [--iterations M] [--wait-bound-ms MS] [--timeout S]

The script runs standalone from a shell on the target; evidence is kept under
`./results/Lock_Futex_Mutual_Exclusion_Validation/` and printed to the
console. The client is `Runner/utils/lock_client.py mutex`.
