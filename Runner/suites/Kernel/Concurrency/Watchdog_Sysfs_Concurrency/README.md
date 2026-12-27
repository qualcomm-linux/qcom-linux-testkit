# Watchdog_Sysfs_Concurrency

Starts `--workers` (default 4, capped at 4 x the online CPU count) parallel
readers per watchdog. Each worker reads the attribute set `--reads` times
(default 50) without opening the device. The invariant attributes
(`identity`, `nowayout`, `min_timeout`, `max_timeout`, `bootstatus`, `options`,
`fw_version`) must match the baseline. `timeout`, `state`, `timeleft` and
`status` are range checked. `timeleft` and `status` take the watchdog lock and
call into the driver.

- The baseline must pass the Watchdog_Sysfs_ABI_Validation attribute contract.
- Every worker must finish within 30 s + 1 s per read. A worker still running
  then is stopped and FAILs, since a read may be blocked on the watchdog lock.
- Each mismatch is kept per worker and logged as a MISMATCH line. The reads
  done, elapsed time and reads per second of each worker are logged.
- New watchdog kernel errors or faults FAIL. An unreadable kernel log records
  SKIP for that check only, with the access status.

Usage: `./run.sh [--workers N] [--reads N]`. Unknown options publish FAIL.

Run from `Runner/suites/Kernel/Concurrency/Watchdog_Sysfs_Concurrency`. Evidence
is written under `results/Watchdog_Sysfs_Concurrency/` in the working directory.

Prerequisites: `CONFIG_WATCHDOG_SYSFS`. Root is not needed. When no watchdog is
registered, the device-tree rule of Watchdog_Sysfs_ABI_Validation applies.
