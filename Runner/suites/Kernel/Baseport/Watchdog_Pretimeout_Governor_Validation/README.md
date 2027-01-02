# Watchdog_Pretimeout_Governor_Validation

Switches the watchdog pretimeout governor through every available value and
lets one bark (pretimeout) happen under the `noop` governor. Destructive.

What is proven, per watchdog with `WDIOF_PRETIMEOUT` (qcom-wdt with its
`wdt_bark` interrupt):

- Every governor listed in `pretimeout_available_governors` (noop and panic
  with qcom.config) is written to `pretimeout_governor` and reads back, while
  the watchdog is fed every second.
- An unknown governor name is refused with EINVAL and leaves the governor
  unchanged.
- With `noop` selected (and read back), the test arms the watchdog with
  `--timeout` (20) and `--pretimeout` (10), capped to `max_timeout` and
  timeout/2, stops pinging and waits for `watchdogN: pretimeout event` in
  `/dev/kmsg`. It must come timeout - pretimeout after the last keepalive
  (within `--tolerance-ms`, default 1000) and the `wdt_bark` count in
  `/proc/interrupts` must rise. The tolerance is provisional until bark
  latency data from several boards exists; the bark is programmed in whole
  seconds of the watchdog clock. The client pings at once, pretimeout
  seconds before the bite.
- Fed every second for one more bark period, no further bark is logged and
  timeleft stays at timeout - 3 or more.
- Timeout, pretimeout and the original governor are restored and read back;
  the magic close stops the watchdog; `boot_id` is unchanged (no reset); no
  `watchdog did not stop` or new watchdog kernel error is logged.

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

- Feature absent: the watchdog has no hardware pretimeout. The Gunyah
  watchdog (`gunyah_wdt.c` declares `WDIOF_SETTIMEOUT | WDIOF_KEEPALIVEPING |
  WDIOF_MAGICCLOSE`) and qcom-wdt without a bark interrupt in the DT.
  Evidence: the `options=` line without 0x0200.
- nowayout: `nowayout` reads 1.
- Kernel config: no governor ABI and `CONFIG_WATCHDOG_PRETIMEOUT_GOV` not set
  (with it set, a missing ABI is a FAIL).
- Image packaging: no `python3` on qcom-console-image and qcom-minimal-image.
- Owner (FF04): another holder than PID 1 systemd, or `--release-systemd 0`.

## Usage

```sh
cd Runner/suites/Kernel/Baseport/Watchdog_Pretimeout_Governor_Validation
./run.sh --timeout 20 --pretimeout 10 --tolerance-ms 1000 --release-systemd 1
```

| Option | Default | Purpose |
|---|---|---|
| `--timeout S` | 20 | timeout of the bark test, 4..120, capped to `max_timeout` |
| `--pretimeout S` | 10 | pretimeout of the bark test, 2..60, capped to timeout/2 |
| `--tolerance-ms MS` | 1000 | allowed bark delay deviation from timeout - pretimeout |
| `--release-systemd 0\|1` | 1 | hand a systemd `RuntimeWatchdogSec` hold over and back |

Needs root.
