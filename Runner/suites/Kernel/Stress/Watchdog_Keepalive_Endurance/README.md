# Watchdog_Keepalive_Endurance

**Destructive and opt-in.** If a keepalive does not reach the watchdog hardware,
the board resets during this test. Run it only on a board reserved for
destructive tests, in a `fresh_boot` job, like the other suites that can reset
the board.

Arms each registered watchdog through its `/dev/watchdogN` and feeds it only
with userspace keepalives (`exec 3>/dev/watchdogN`, one write every
`--interval` seconds) for `timeout` + `--beyond-seconds`. Surviving past the
timeout proves that each keepalive reaches the hardware. Then it stops the
watchdog with the magic close (`V` and close).

Per watchdog it asserts:

- `state` is active while the device is open;
- before and after every keepalive `timeleft` is above 0 before, rises after
  the write and stays at most `timeout`; the lowest value is reported;
- the hold lasted longer than `timeout`;
- after the magic close `state` is inactive;
- no new watchdog kernel errors and no `watchdog did not stop!`,
  `nowayout prevents watchdog being stopped!` or `Failed to stop watchdog` are
  logged.

Safety:

- A watchdog with `nowayout=1`, or whose `timeout - pretimeout` is shorter than
  three keepalive intervals, is never opened (SKIP). A watchdog whose hold would
  exceed `--max-hold-seconds` (default 120) records SKIP.
- EXIT, HUP, INT, TERM and PIPE traps always send the magic close. SIGKILL
  cannot be trapped: killing the test while it holds the device resets the
  board after the timeout.
- The magic close leaves the watchdog stopped until the device is opened again
  or the board reboots, which is logged as WARN, unless systemd takes it back
  after the hand-off below.
- A device held by another process (EBUSY, for example systemd
  `RuntimeWatchdogSec`) records SKIP with its holders, unless the systemd
  hand-off below applies. When no watchdog could be armed the test ends SKIP,
  or FAIL when a check failed.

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

Usage:

```sh
./run.sh [--interval S] [--beyond-seconds S] [--max-hold-seconds S] \
         [--release-systemd 0|1]
```

Defaults: `--interval 2`, `--beyond-seconds 2`, `--max-hold-seconds 120`,
`--release-systemd 0`.
Unknown options publish FAIL. Run from
`Runner/suites/Kernel/Stress/Watchdog_Keepalive_Endurance`.

Prerequisites: root (SKIP otherwise) and `CONFIG_WATCHDOG_SYSFS`. When no
watchdog is registered, the device-tree rule of Watchdog_Sysfs_ABI_Validation
applies. Watchdog_Keepalive_MagicClose is the non-destructive keepalive test:
its whole hold (`--pings` x `--interval`, default 3 x 2 s) must stay below
`timeout - pretimeout`, so it never holds past the timeout.
