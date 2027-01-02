# Watchdog_CPU_Hotplug_Concurrency

Keeps an armed watchdog fed from userspace while CPUs go offline and online,
including the CPU that receives the bark interrupt. Destructive.

What is proven, per watchdog:

- The `noop` governor is selected (with a pretimeout), the watchdog is armed
  (`--timeout` 20, `--pretimeout` 10) and fed every `--feed-ms` by the client
  thread, and the `wdt_bark` interrupt is routed to the highest
  hot-pluggable CPU (`/proc/irq/N/smp_affinity_list`, restored afterwards).
  It is routed there again before each offline of that CPU, because the
  offline moves the interrupt to the remaining online CPUs.
- `--cycles` times (default 3), every hot-pluggable CPU except the boot CPU0
  goes offline and online through `cpu_hotplug_cycle_once` (online mask,
  pinned task, CPUFreq policy and MIDR checks). After each CPU: no
  `pretimeout event` since the start, a keepalive within two feeder periods,
  and timeleft within timeout - 2 - period .. timeout. The bark IRQ effective
  affinity is printed before and after each CPU.
- At the end the feeder stops and one bark must still be delivered,
  timeout - pretimeout after the last keepalive, with the `wdt_bark` count
  rising by exactly one over the whole test.
- All CPUs are online again, `boot_id` is unchanged and no new watchdog or
  hotplug kernel error is logged.

A watchdog without a pretimeout (Gunyah) runs the hotplug loop with the
keepalive and timeleft checks only.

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

- Feature absent: no CPU other than CPU0 is hot-pluggable (no writable
  `cpuN/online`, `CONFIG_HOTPLUG_CPU`). Evidence: the `hotplug_cpus=` line.
- nowayout: `nowayout` reads 1.
- Image packaging: no `python3` on qcom-console-image and qcom-minimal-image.
- Owner (FF04): another holder than PID 1 systemd, or `--release-systemd 0`.

## Usage

```sh
cd Runner/suites/Kernel/Concurrency/Watchdog_CPU_Hotplug_Concurrency
./run.sh --cycles 3 --timeout 20 --pretimeout 10 --feed-ms 1000 --release-systemd 1
```

| Option | Default | Purpose |
|---|---|---|
| `--cycles N` | 3 | offline/online passes, 1..20 |
| `--timeout S` | 20 | timeout, 4..120, capped to `max_timeout` |
| `--pretimeout S` | 10 | pretimeout, 2..60, capped to timeout/2 |
| `--feed-ms MS` | 1000 | feeder keepalive period, 200..2000 |
| `--release-systemd 0\|1` | 1 | hand a systemd `RuntimeWatchdogSec` hold over and back |

Needs root and `taskset` (util-linux).
