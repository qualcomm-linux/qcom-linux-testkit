# Watchdog_Keepalive_MagicClose

Arms each registered watchdog through its `/dev/watchdogN`, keeps it alive and
stops it with the magic close, in shell (`exec 3>/dev/watchdogN`, one write per
keepalive, then `V` and close).

Per watchdog it asserts:

- `state` is active while the device is open;
- before and after each of `--pings` keepalives (default 3, every `--interval`
  seconds, default 2) `timeleft` is above 0 before, rises after the write and
  stays at most `timeout`;
- after the magic close `state` is inactive;
- no new watchdog kernel errors and no `watchdog did not stop!`,
  `nowayout prevents watchdog being stopped!` or `Failed to stop watchdog` are
  logged.

Safety:

- A watchdog with `nowayout=1`, or whose `timeout - pretimeout` is shorter than
  three keepalive intervals or than the `--pings` x `--interval` hold, is never
  opened (SKIP). qcom-wdt barks `pretimeout` seconds before the bite, and
  sbsa_gwdt defaults to a 10 s timeout. The default hold is 3 x 2 s; holds
  past the timeout belong to Watchdog_Keepalive_Endurance.
- EXIT, HUP, INT, TERM and PIPE traps always send the magic close. SIGKILL
  cannot be trapped: killing the test while it holds the device resets the
  board after the timeout.
- The magic close leaves the watchdog stopped until the device is opened again
  or the board reboots, which is logged as WARN, unless systemd takes it back
  after the hand-off below.
- A watchdog left running by firmware reads `state` inactive. It is logged when
  its driver reports `timeleft` (sbsa_gwdt, gunyah-wdt); for qcom-wdt it cannot
  be detected from sysfs.

When another process holds the device (EBUSY, for example systemd
`RuntimeWatchdogSec`), that watchdog records SKIP with the holders found under
`/proc`, unless the systemd hand-off below applies.
Watchdog_Userspace_Keepalive checks that such a holder keeps it fed. When no
watchdog could be armed the test ends SKIP, or FAIL when a check failed.

systemd hand-off (`--release-systemd 1`, enabled in the YAML):

- Applies only when PID 1 systemd alone holds the device for
  `RuntimeWatchdogSec` (Yocto qcom images set 30 s) and `nowayout` is 0. The
  test saves the systemd manager property `RuntimeWatchdogUSec` (also logging
  `systemctl show -p RuntimeWatchdogUSec`) and sets it to 0 with `busctl
  set-property`, or `dbus-send` without busctl. systemd then disarms the
  watchdog, magic-closes it and releases the device, which the test waits for
  (10 s at most).
- The restore runs right after the test's own magic close, and from the
  cleanup and EXIT trap on every other exit path. It sets the property back
  (USEC_INFINITY drops the runtime override; the saved value is set itself
  when the configured one differs), then requires systemd to hold the device
  again, `state` active and, when the driver reports `timeleft`, a rise of
  `timeleft` within `timeout`/2 + 3 s, the systemd keepalive. A failed
  restore is a FAIL that starts with `SAFETY:` and prints the `busctl`
  command that re-arms the system watchdog by hand.
- With `nowayout=1` the watchdog is never opened, so systemd keeps it.
  Without the option, with another holder, or when `RuntimeWatchdogUSec`
  cannot be set (no busctl or dbus-send, or a read-only property on an old
  systemd), the watchdog records SKIP naming which applies. A bus call
  that fails otherwise, such as a bus connect error or a timeout, is a FAIL
  that prints the busctl or dbus-send output.
- The test feeds the watchdog every `--interval` seconds from its open to
  its magic close, and systemd holds it before and after, so it is never
  armed without a feeder.
- Killing the test with SIGKILL after systemd released the device leaves the
  system watchdog disarmed until reboot, except while the test holds it,
  where the board resets after the timeout.

Usage: `./run.sh [--pings N] [--interval S] [--release-systemd 0|1]`
(default `--release-systemd 0`). Unknown options publish FAIL.
Run from `Runner/suites/Kernel/Baseport/Watchdog_Keepalive_MagicClose`.

Prerequisites: root (SKIP otherwise) and `CONFIG_WATCHDOG_SYSFS`. When no
watchdog is registered, the device-tree rule of Watchdog_Sysfs_ABI_Validation
applies. Watchdog_Keepalive_Endurance holds the device past its timeout.
