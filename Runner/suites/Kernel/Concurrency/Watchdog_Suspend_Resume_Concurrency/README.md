# Watchdog_Suspend_Resume_Concurrency

Keeps an armed watchdog fed from userspace across system suspend cycles
longer than its timeout. Destructive.

What is proven, per watchdog:

- The `noop` governor is selected (with a pretimeout), the watchdog is armed
  (`--timeout` 30, `--pretimeout` 10) and fed every `--feed-ms` by the
  client thread. The timeout is the image's 30 s systemd
  `RuntimeWatchdogSec` (capped to `max_timeout`), so suspend entry and resume
  are judged against a bark 20 s after the last keepalive.
- `--cycles` times (default 3), `rtcwake -m MODE -s S` (default `mem`, S =
  timeout + 10) suspends the board. The suspend is measured as CLOCK_BOOTTIME
  minus CLOCK_MONOTONIC_RAW, and the suspend_stats `success` counter
  (`suspend_read_counter` in `Runner/utils/lib_suspend.sh`) must rise; a
  kernel without the counter is logged as unavailable, not read as 0. The
  cycle must enter the variant MODE selects: `mem` the one
  `/sys/power/mem_sleep` selects, `freeze` s2idle, checked against the
  kernel's `PM: suspend entry (<variant>)` line
  (`suspend_state_mode_conflict`). No bite resets the board while suspended:
  qcom-wdt and the Gunyah watchdog stop in their suspend callbacks and
  restart on resume.
- After each cycle the wakeup IRQ (`/sys/power/pm_wakeup_irq`), every
  suspend_stats counter, the last failed device and step, the PM test level
  and the PM kernel lines are printed (`suspend_wakeup_evidence_log`), so an
  early wake can be traced from the console log. Kernel errors of other
  drivers in the cycle (for example an SMMU fault or a USB resume error) are
  printed as information; the closing kernel log check covers the watchdog
  paths only.
- After each resume: `state` active, a keepalive within two feeder periods,
  timeleft within timeout - 3 .. timeout and no `pretimeout event` since the
  cycle started.
- The longest suspend lasted longer than the timeout, `boot_id` is unchanged
  and no new watchdog kernel error is logged.

Safety: the qcom.config default pretimeout governor is panic, so a bark would
panic the board. Before it stops pinging, the test selects the `noop`
governor and reads it back, and it restores the original governor, timeout
and pretimeout on every exit path (cleanup and EXIT/HUP/INT/TERM/PIPE traps).
The bark wait ends at most 3 s and at least half the pretimeout before the
bite (the client refuses a wait that does not end 1 s before the timeout),
and the client pings at once when the bark is seen. Destructive: run only on
a board reserved for it, in a fresh boot (LAVA `fresh_boot`); a failure of
the governor switch or of the feeder resets the board.

The ioctls (`WDIOC_GETSUPPORT`, `GETBOOTSTATUS`, `SETTIMEOUT`, `GETTIMEOUT`,
`GETTIMELEFT`, `SETPRETIMEOUT`, `GETPRETIMEOUT`, `SETOPTIONS`, `KEEPALIVE`)
go through `Runner/utils/watchdog_ioctl_client.py`, which holds the device in
a session driven line by line from `run.sh` (`Runner/utils/lib_watchdog.sh`).
Every command and reply is printed as `[wdt] >` / `[wdt] <`. The client stops
the watchdog with the magic close on `close`, on end of input and on
TERM/INT/HUP; SIGKILL cannot be trapped and leaves the board to the bite.
kselftest `tools/testing/selftests/watchdog/watchdog-test.c` is the reference
for the ioctl use.

systemd holds `/dev/watchdog0` for `RuntimeWatchdogSec` on Yocto qcom images.
With `--release-systemd 1` (YAML `RELEASE_SYSTEMD`) the test sets the manager
property `RuntimeWatchdogUSec` to 0 so that systemd closes the device, and
gives it back afterwards (`watchdog_systemd_release` / `watchdog_systemd_restore`
in functestlib); a failed hand-back is a FAIL starting with `SAFETY:`.

## Image applicability

| Component | Packaging | qcom-multimedia-image (base) | qcom-multimedia-proprietary-image (overlay) | qcom-console-image / qcom-minimal-image |
|---|---|---|---|---|
| qcom-wdt | meta-qcom `linux-qcom_6.18.bb`: `KBUILD_DEFCONFIG = "defconfig"` (`CONFIG_QCOM_WDT=m`) | yes | yes | yes |
| Gunyah watchdog | `arch/arm64/configs/qcom.config` (`KBUILD_CONFIG_EXTRA`): `CONFIG_GUNYAH_WATCHDOG=y` | yes | yes | yes |
| noop and panic pretimeout governors | `qcom.config`: `CONFIG_WATCHDOG_PRETIMEOUT_GOV=y`, `_GOV_NOOP=y`, `_GOV_PANIC=y`, `_DEFAULT_GOV_PANIC=y` | yes | yes | yes |
| python3 | `packagegroup-qcom-test-pkgs` (`python3-dbus`), in `qcom-multimedia-image.bb` | yes | yes (requires `qcom-multimedia-image.bb`) | not shipped: SKIP |
| systemd runtime watchdog | meta-qcom-distro `qcom-base.inc`: `WATCHDOG_RUNTIME_SEC:pn-systemd = "30"` | holds `/dev/watchdog0` | holds `/dev/watchdog0` | holds `/dev/watchdog0` |

`rtcwake` comes from util-linux, which `packagegroup-qcom-test-pkgs` ships.

## Expected SKIPs

- Feature absent: `/sys/power/state` has no `MODE` entry (`CONFIG_SUSPEND`),
  or no RTC has a `wakealarm` attribute. Evidence: the `Suspend:` and
  `[RTC-DEVICE]` lines.
- nowayout: `nowayout` reads 1.
- Image packaging: no `python3` on qcom-console-image and qcom-minimal-image.
- Owner (FF04): another holder than PID 1 systemd, or `--release-systemd 0`.

## Usage

```sh
cd Runner/suites/Kernel/Concurrency/Watchdog_Suspend_Resume_Concurrency
./run.sh --cycles 3 --timeout 30 --pretimeout 10 --mode mem --release-systemd 1
```

| Option | Default | Purpose |
|---|---|---|
| `--cycles N` | 3 | suspend/resume cycles, 1..10 |
| `--timeout S` | 30 | timeout, 4..60, capped to `max_timeout` |
| `--pretimeout S` | 10 | pretimeout, 2..30, capped to timeout/2 |
| `--suspend-seconds S` | timeout + 10 | rtcwake sleep, must exceed the timeout |
| `--mode mem\|freeze` | mem | rtcwake mode |
| `--feed-ms MS` | 1000 | feeder keepalive period, 200..2000 |
| `--release-systemd 0\|1` | 1 | hand a systemd `RuntimeWatchdogSec` hold over and back |

Needs root.
