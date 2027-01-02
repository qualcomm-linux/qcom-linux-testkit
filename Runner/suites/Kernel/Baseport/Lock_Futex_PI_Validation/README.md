# Lock_Futex_PI_Validation

Validates futex priority inheritance (`FUTEX_LOCK_PI` / `FUTEX_UNLOCK_PI`,
`kernel/futex/pi.c` on top of `kernel/locking/rtmutex.c`). Three processes
share one CPU (`--cpu`, default the highest CPU the suite may use), with
SCHED_FIFO priorities taken from the low, medium and high part of the
system's SCHED_FIFO range:

1. The low-priority holder takes the PI lock. The futex word must hold its
   TID, a second `FUTEX_LOCK_PI` by the holder must fail with `EDEADLK`,
   `FUTEX_UNLOCK_PI` by another process with `EPERM` and
   `FUTEX_TRYLOCK_PI` of the held word with `EWOULDBLOCK`.
2. A medium-priority CPU hog starts; the holder must make no progress
   (priority inversion set up) and still run at its own priority.
3. A high-priority waiter blocks in `FUTEX_LOCK_PI`. The holder must then
   run at the waiter's priority, read from its own `/proc/<tid>/sched`
   `prio` and `/proc/<tid>/stat` priority and sampled from outside, hold
   the lock for `--hold-ms` and unlock.
4. The waiter must get the lock within `--wait-bound-ms` with its TID in
   the futex word, unlock cleanly, and the holder must be back at its own
   priority.

The kernel log of the run must carry no lock fault. The suite needs root (or
an `RLIMIT_RTPRIO` that allows SCHED_FIFO) and two CPUs; otherwise it SKIPs
and says why. A kernel without `CONFIG_FUTEX_PI` SKIPs with the config line.

## Images

The suites drive kernel code that every image builds (futexes, file locks,
VFS, memory management and pipes), so they run on Yocto base, overlay, debug
and RT images and on Debian, Ubuntu and CentOS alike. The only userspace
requirement is python3 with its ctypes module: on Yocto it comes with
`packagegroup-qcom-test-pkgs` (`python3-dbus`) in the multimedia images; on
the native distros the package provider installs `python3` when it is
missing. Without it the suite SKIPs and names the missing piece.

## Usage

    ./run.sh [--cpu N|auto] [--hold-ms MS] [--wait-bound-ms MS] [--hog-max-ms MS]

The hog stops by itself after `--hog-max-ms`. The client is
`Runner/utils/lock_client.py pi`.
