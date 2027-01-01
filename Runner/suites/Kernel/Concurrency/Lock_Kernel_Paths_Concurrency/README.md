# Lock_Kernel_Paths_Concurrency

Runs a mixed multi-process load on kernel sleeping locks and spinlocks for
`--seconds` (default 60), sized from the online CPU count (`--cpus`):

| Load | Per | Kernel locks | Worker invariant |
|---|---|---|---|
| file workers: rename in a directory, hard link into a second one, cross-directory rename back, unlink, atomic replace | CPU | directory `i_rwsem`, `lock_rename` and `s_vfs_rename_mutex` (`fs/namei.c`), dcache `rename_lock` | each worker's files exist once, with link count 1 and the last data written |
| memory threads: mmap, fault by memset, verify, `MADV_DONTNEED` and verify zero, munmap, plus a `/proc/self/maps` reader | CPU (in processes of two CPUs) | `mmap_lock` and per-VMA locks (`mm/mmap_lock.c`) | memory holds the pattern, then zeroes |
| pipe ping-pong pairs | two CPUs | `pipe->mutex` (`fs/pipe.c`) | every message comes back intact and in sequence |
| pipe fan-in: PIPE_BUF records from many writers to one reader | CPU | `pipe->mutex` | every record whole, per-writer order kept (writes up to PIPE_BUF are atomic) |
| futex mutex, as in Lock_Futex_Mutual_Exclusion_Validation | 2 per CPU | futex hash bucket locks | exact counter, no overlap, no lost wakeup |

A worker that makes no progress for `--stall-s` (a generic bound) FAILs
with its `/proc/<pid>/wchan` and stack. The kernel log of the window must
carry no hung task, soft or hard lockup, RCU stall, spinlock or rwsem debug
report, circular or recursive locking report, or BUG/WARNING in the lock
code; the scan prints what it read, dropped and counted. The console lists
the lock detectors the running kernel has (`[LOCK-DETECTORS]`).

## Images

The suites drive kernel code that every image builds (futexes, file locks,
VFS, memory management and pipes), so they run on Yocto base, overlay, debug
and RT images and on Debian, Ubuntu and CentOS alike. The only userspace
requirement is python3 with its ctypes module: on Yocto it comes with
`packagegroup-qcom-test-pkgs` (`python3-dbus`) in the multimedia images; on
the native distros the package provider installs `python3` when it is
missing. Without it the suite SKIPs and names the missing piece.

The debug image is the stronger detector: `kernel/configs/debug.config`
adds `CONFIG_DEBUG_SPINLOCK`, `CONFIG_DEBUG_RWSEMS`,
`CONFIG_DETECT_HUNG_TASK`, `CONFIG_SOFTLOCKUP_DETECTOR` and
`CONFIG_HARDLOCKUP_DETECTOR`, so validate it with `distro=debug` as well.

## Usage

    ./run.sh [--seconds S] [--cpus N|auto] [--stall-s S] [--wait-bound-ms MS]

The clients are `Runner/utils/lock_client.py paths` and `mutex --seconds`.
