# Watchdog_Timeout_Control_Validation

Sets the watchdog timeout and pretimeout across their whole range through the
watchdog ioctls and checks that the watchdog core and the driver apply each
value, while the watchdog stays armed and pinged. Runs on every board.

What is proven, per watchdog (qcom-wdt, Gunyah watchdog or any other provider):

- `WDIOC_GETSUPPORT` and `WDIOC_GETBOOTSTATUS` agree with the sysfs
  `options`, `identity` and `bootstatus`.
- Every timeout from `min_timeout` to `max_timeout` (all values when the
  range has at most 64, otherwise the boundaries, max/2 and 10/30/60) is
  accepted: `WDIOC_SETTIMEOUT` returns it, `WDIOC_GETTIMEOUT` and sysfs
  `timeout` read it, `state` is active, and `WDIOC_GETTIMELEFT` and sysfs
  `timeleft` are at most the new timeout and at least timeout - 1 (the set
  pings the watchdog).
- 0 and `max_timeout` + 1 are refused with EINVAL and leave the timeout
  unchanged (`watchdog_timeout_invalid`).
- With `WDIOF_PRETIMEOUT`: pretimeout 0, 1, timeout/2 and timeout - 1 are
  accepted and reflected by `WDIOC_GETPRETIMEOUT` and sysfs `pretimeout`;
  timeout and timeout + 1 are refused with EINVAL and leave it unchanged
  (`watchdog_pretimeout_invalid`). Without it (Gunyah): `WDIOC_SETPRETIMEOUT`
  is refused with EOPNOTSUPP and `WDIOC_GETPRETIMEOUT` reads 0.
- The original timeout and pretimeout are restored.
- `WDIOC_SETOPTIONS` `WDIOS_DISABLECARD` twice: state inactive, timeleft 0;
  `WDIOS_ENABLECARD` twice: state active, timeleft timeout - 1 .. timeout;
  then a write and `WDIOC_KEEPALIVE` ping it.
- The magic close stops it (state inactive), and no `watchdog did not stop`,
  `Failed to stop watchdog` or `pretimeout event` line and no new watchdog
  kernel error is logged.

The sweep runs with pretimeout 0, because qcom-wdt programs the bark at
timeout - pretimeout: a timeout at or below the pretimeout would put the
bark at the keepalive. Each short timeout and each early pretimeout is left
again within the same client command (`set NAME VALUE THEN`), so a 1 s timeout
or a bark 1 s after the keepalive never waits on the shell or the console; the
client runs SCHED_FIFO (`--rt-priority`, default 50). No timeout or
pretimeout is set while the card is disabled: qcom-wdt reprograms and enables
the hardware on every set without checking that the watchdog is active.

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

## Expected SKIPs

- nowayout: `nowayout` reads 1 (`CONFIG_WATCHDOG_NOWAYOUT=y` or the
  `nowayout` module parameter). A magic close cannot stop it, so the device is
  never opened. Evidence: the `nowayout=1` line.
- Image packaging: no `python3` on qcom-console-image and qcom-minimal-image,
  which do not include `packagegroup-qcom-test-pkgs`.
- Owner (FF04): another process than PID 1 systemd holds the device, or
  `--release-systemd 0`; the holders are printed.
- No watchdog registered: the device-tree rule of
  `watchdog_finish_unregistered` (SKIP without an enabled watchdog node).

## Usage

```sh
cd Runner/suites/Kernel/Baseport/Watchdog_Timeout_Control_Validation
./run.sh --release-systemd 1
./run.sh --help
```

| Option | Default | Purpose |
|---|---|---|
| `--release-systemd 0\|1` | 0 (YAML 1) | hand a systemd `RuntimeWatchdogSec` hold over and back |
| `--rt-priority 0..99` | 50 | SCHED_FIFO priority of the ioctl client, 0 for a normal task |

Needs root. Evidence: `results/Watchdog_Timeout_Control_Validation/run-*`
under the current directory; every value is also printed on the console.
