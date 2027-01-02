# Watchdog_Bark_Latency_KPI

Measures the delay from a keepalive to the watchdog bark against the
programmed timeout - pretimeout. Destructive.

Per watchdog with `WDIOF_PRETIMEOUT`, with the `noop` governor, `--samples`
times (default 5): the client pings, waits without pinging for
`watchdogN: pretimeout event` and pings at once. The latency is the
`/dev/kmsg` time of the event minus the CLOCK_MONOTONIC_RAW time of the ping;
both are put on one clock through a marker record the client writes to
`/dev/kmsg` right before each wait. Defaults: timeout 10, pretimeout 5, so 5000
ms are expected.

Output: one `sample N latency=... expected=... deviation=...` line per
sample, a `KPI <watchdog> bark latency: n= median_ms= min_ms= max_ms=` line
and the `bark_latency.csv` rows (`watchdog,sample,timeout_s,pretimeout_s,
expected_ms,latency_ms,deviation_ms,irq_delta`) on the console. FAIL for a
missed bark or a sample deviating by more than `--tolerance-ms` (default
500); `boot_id` must be unchanged. The tolerance is provisional until bark
latency data from several boards exists; the bark is programmed in whole
seconds of the watchdog clock.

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

## Expected SKIPs

- Feature absent: no hardware pretimeout (Gunyah watchdog, qcom-wdt without a
  bark interrupt). Evidence: the `options=` line without 0x0200.
- nowayout: `nowayout` reads 1.
- Image packaging: no `python3` on qcom-console-image and qcom-minimal-image.
- Owner (FF04): another holder than PID 1 systemd, or `--release-systemd 0`.

## Usage

```sh
cd Runner/suites/Kernel/KPI/Watchdog_Bark_Latency_KPI
./run.sh --samples 5 --timeout 10 --pretimeout 5 --tolerance-ms 500 --release-systemd 1
```

| Option | Default | Purpose |
|---|---|---|
| `--samples N` | 5 | barks to measure, 1..50 |
| `--timeout S` | 10 | timeout, 4..120, capped to `max_timeout` |
| `--pretimeout S` | 5 | pretimeout, 2..60, capped to timeout/2 |
| `--tolerance-ms MS` | 500 | largest allowed deviation of a sample |
| `--release-systemd 0\|1` | 1 | hand a systemd `RuntimeWatchdogSec` hold over and back |

Needs root.
