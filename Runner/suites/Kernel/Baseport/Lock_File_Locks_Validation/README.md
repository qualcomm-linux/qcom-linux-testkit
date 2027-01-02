# Lock_File_Locks_Validation

Validates advisory file locks across processes (`fs/locks.c`): `flock`,
POSIX `fcntl` record locks and open file description (OFD) locks, on a file
under the suite's evidence directory.

| Check | Kinds | Expectation |
|---|---|---|
| counter | flock, POSIX, OFD, POSIX+OFD mixed | `2 x online CPUs` processes increment a counter in the file under the lock; it must hold workers x iterations |
| range_conflict / range_adjacent | POSIX, OFD | a held write lock on [0,100) refuses a write on [50,150) and a read on [60,70), accepts [100,200) |
| getlk_reports_holder | POSIX, OFD | `F_GETLK` / `F_OFD_GETLK` report the holder's range and pid (-1 for OFD) |
| proc_locks | POSIX, OFD | `/proc/locks` lists the held lock with its pid, inode and range |
| shared_vs_exclusive | all | two read locks coexist, a write lock is refused, `/proc/locks` shows READ |
| flock_posix_independent | flock, POSIX | a POSIX lock is granted while another process holds `flock` LOCK_EX |
| release_on_exit / release_on_kill | all | the lock is free once the holder exits or is killed with SIGKILL |
| close_other_fd | POSIX, OFD | closing another descriptor of the file drops POSIX locks, keeps OFD locks |
| posix_deadlock | POSIX | A holds byte 0 and waits for byte 1, B holds byte 1 and asks for byte 0: B gets `EDEADLK` (`posix_locks_deadlock()`), `/proc/locks` shows A's blocked request, and A gets byte 1 once B exits |

OFD locks have no deadlock detection by design (`posix_locks_deadlock()`
skips `FL_OFDLCK`), so no OFD cycle is attempted. The kernel log of the run
must carry no lock fault.

## Images

The suites drive kernel code that every image builds (futexes, file locks,
VFS, memory management and pipes), so they run on Yocto base, overlay, debug
and RT images and on Debian, Ubuntu and CentOS alike. The only userspace
requirement is python3 with its ctypes module: on Yocto it comes with
`packagegroup-qcom-test-pkgs` (`python3-dbus`) in the multimedia images; on
the native distros the package provider installs `python3` when it is
missing. Without it the suite SKIPs and names the missing piece.

## Usage

    ./run.sh [--workers N|auto] [--iterations M] [--timeout S]

The client is `Runner/utils/lock_client.py filelocks`.
