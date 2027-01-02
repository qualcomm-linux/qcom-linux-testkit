# Lock_Futex_KPI

Measures futex lock performance over `--repeats` measurements (default 5):

| KPI | How | Unit |
|---|---|---|
| uncontended | one process, lock/unlock pairs for `--seconds`; every unlock issues `FUTEX_WAKE` | ops/s |
| contended | `--contenders` processes (default online CPUs) on one lock word, sleeping in `FUTEX_WAIT` | ops/s |
| wake p50, p99 | a waiter sleeps in `FUTEX_WAIT`; the time from the waker's `FUTEX_WAKE` call to the waiter's return, `--wake-rounds` samples | us |

Median, min and max go to `kpi.tsv` and the console. Goals
(`--min-uncontended-ops`, `--min-contended-ops`, `--max-wake-p50-us`,
`--max-wake-p99-us`) are optional and unset by default, so the values are
reported only until a baseline exists. A KPI that could not be measured
FAILs.

## Images

The suites drive kernel code that every image builds (futexes, file locks,
VFS, memory management and pipes), so they run on Yocto base, overlay, debug
and RT images and on Debian, Ubuntu and CentOS alike. The only userspace
requirement is python3 with its ctypes module: on Yocto it comes with
`packagegroup-qcom-test-pkgs` (`python3-dbus`) in the multimedia images; on
the native distros the package provider installs `python3` when it is
missing. Without it the suite SKIPs and names the missing piece.

## Usage

    ./run.sh [--repeats N] [--seconds S] [--contenders N|auto] [--wake-rounds N]
             [--min-uncontended-ops N] [--min-contended-ops N]
             [--max-wake-p50-us U] [--max-wake-p99-us U]
