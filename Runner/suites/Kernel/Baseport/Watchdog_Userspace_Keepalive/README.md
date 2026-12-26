# Watchdog_Userspace_Keepalive

Checks that a watchdog which userspace holds open is kept fed. systemd holds
`/dev/watchdog0` when `RuntimeWatchdogSec` is set (30 s on Yocto qcom-base
images) and pings it every half timeout; a watchdog daemon does the same.

Per watchdog with `state` active, it logs the holding processes found under
`/proc/*/fd` (all of them only as root), samples `timeleft` once per second
for `timeout` + 2 s, which spans at least two ping intervals, and asserts that
every sample is readable, none is 0 and `timeleft` rises at least once, which
a ping causes. The samples are saved as `watchdogN-timeleft.txt`.

- The attributes must pass the Watchdog_Sysfs_ABI_Validation contract.
- A watchdog with `state` inactive has no userspace holder and records SKIP. One
  left running by firmware is logged when its driver reports `timeleft`
  (sbsa_gwdt, gunyah-wdt); for qcom-wdt it cannot be detected from sysfs.
- A window above `--timeleft-max-seconds` (default 70) records SKIP.
- New watchdog kernel errors or faults FAIL. An unreadable kernel log records
  SKIP for that check only, with the access status.
- When no watchdog is held open the test ends SKIP, or FAIL when a check failed.

Usage: `./run.sh [--timeleft-max-seconds S]`. Unknown options publish FAIL.
Run from `Runner/suites/Kernel/Baseport/Watchdog_Userspace_Keepalive`.

Prerequisites: `CONFIG_WATCHDOG_SYSFS`. Read-only, the device is never opened;
root is only needed to see holders owned by other users. When no watchdog is
registered, the device-tree rule of Watchdog_Sysfs_ABI_Validation applies.
Watchdog_Keepalive_MagicClose arms a watchdog that nobody holds.
