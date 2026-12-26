# Watchdog_Sysfs_Stability

Reads every watchdog's sysfs attributes `--iterations` times (default 500)
without opening the device, and checks that the kernel stays stable.

- The baseline must pass the Watchdog_Sysfs_ABI_Validation attribute contract.
- Every iteration must read the same `identity`, `nowayout`, `min_timeout`,
  `max_timeout`, `bootstatus`, `options` and `fw_version`, and a valid
  `timeout`, `state`, `timeleft` and `status`. Userspace may change those four,
  so they are range checked, not compared. The first deviation or a vanished
  entry FAILs that watchdog.
- Leaks: file handles (+128) and tasks (+32) over the whole run, and SUnreclaim
  and kernel-held memory over the second half, both as total growth
  (`--max-unreclaim-growth-kb`, default 4096; `--max-kernel-mem-growth-kb`,
  default 16384) and as the SUnreclaim growth rate per iteration
  (`--max-unreclaim-bytes-per-iteration`, default 4096). The rate needs 5
  intervals of 25 iterations and records SKIP below that. Every sample in
  `resources.log` carries `mono_ms`, its monotonic time, and the verdict also
  gives the rate in kB/s.
- With kmemleak (`CONFIG_DEBUG_KMEMLEAK` and debugfs), unreferenced objects from
  watchdog, kernfs or sysfs read code found after the run FAIL. Without it only
  the counters judge leaks.
- New watchdog kernel errors or faults FAIL. An unreadable kernel log records
  SKIP for that check only, with the access status.

Usage:

```sh
./run.sh [--iterations N] [--max-unreclaim-growth-kb KB] [--max-kernel-mem-growth-kb KB] \
         [--max-unreclaim-bytes-per-iteration B]
```

Run from `Runner/suites/Kernel/Stress/Watchdog_Sysfs_Stability`. Evidence is
written under `results/Watchdog_Sysfs_Stability/` in the working directory.

Prerequisites: `CONFIG_WATCHDOG_SYSFS`. Root is not needed. When no watchdog is
registered, the device-tree rule of Watchdog_Sysfs_ABI_Validation applies.
Whether userspace keeps an active watchdog fed is checked by
Watchdog_Userspace_Keepalive.
