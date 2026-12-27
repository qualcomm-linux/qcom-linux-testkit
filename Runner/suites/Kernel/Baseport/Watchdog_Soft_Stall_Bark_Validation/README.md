# Watchdog_Soft_Stall_Bark_Validation

Starves the userspace watchdog feeder with a soft stall of every CPU and
checks that the bark reports it before the bite, and that the system recovers
when the stall ends. Destructive.

What is proven, per watchdog with `WDIOF_PRETIMEOUT`:

- With the `noop` governor, `cpu_rt_stall_start` (`Runner/utils/functestlib.sh`)
  saves `sched_rt_runtime_us`, sets it to -1 and runs one SCHED_FIFO busy loop
  per online CPU for timeout - pretimeout plus a third of the pretimeout (2 to
  4 s). Each loop ends by itself on a `/proc/uptime` deadline (boot time,
  never stepped), and `cpu_rt_stall_stop` restores the runtime limit. With
  the defaults (timeout 20, pretimeout 10) the stall lasts 13 s: 10 s to the
  bark, and the bite stays at least 6 s away.
- The fair deadline server (`kernel/sched/deadline.c`, 50 ms of every 1 s
  per CPU) runs SCHED_OTHER tasks even under SCHED_FIFO loops with
  `sched_rt_runtime_us=-1`. Without it off, the feeder keeps pinging and no
  stall happens. So for the stall only, `sched_fair_server_disable` writes 0
  to debugfs `sched/fair_server/cpuN/runtime` (mounting debugfs when needed),
  and `sched_fair_server_restore` writes the saved values back and checks
  them, also from cleanup. Kernels without the fair server skip this step. A board whose `max_timeout`
  leaves no room for a stall that outlasts the bark by 2 s and ends a feed
  period + 2 s before the bite is a SKIP, with the values printed.
- The loops ran to their deadline (the monotonic time the shell waited for
  them); the feeder (a normal thread pinging every `--feed-ms`) had a gap
  longer than timeout - pretimeout, so the stall was real.
- Exactly one `watchdogN: pretimeout event` was logged, timeout - pretimeout
  (+-1 s) after the last keepalive before the stall.
- After the stall the feeder pings again within two periods, timeleft is
  timeout - 3 .. timeout, `boot_id` is unchanged and no new watchdog kernel error is logged. RCU
  stall, lockup and hung task lines are printed as evidence, not judged: the
  stall is their cause.

Safety: the qcom.config default pretimeout governor is panic, so a bark would
panic the board. Before it stops pinging, the test selects the `noop`
governor and reads it back, and it restores the original governor, timeout
and pretimeout on every exit path (cleanup and EXIT/HUP/INT/TERM/PIPE traps).
The stall ends on its own deadline even if the shell is lost, and the
cleanup stops the loops and restores `sched_rt_runtime_us` on every exit
path. Destructive: run only on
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
| chrt, taskset | `packagegroup-qcom-test-pkgs` (`util-linux`), in `qcom-multimedia-image.bb` | yes | yes (requires `qcom-multimedia-image.bb`) | not shipped: SKIP |
| systemd runtime watchdog | meta-qcom-distro `qcom-base.inc`: `WATCHDOG_RUNTIME_SEC:pn-systemd = "30"` | holds `/dev/watchdog0` | holds `/dev/watchdog0` | holds `/dev/watchdog0` |

## Expected SKIPs

- Feature absent: no hardware pretimeout (Gunyah watchdog, qcom-wdt without a
  bark interrupt). Evidence: the `options=` line without 0x0200.
- nowayout: `nowayout` reads 1.
- Image packaging: no `python3`, `chrt` or `taskset` on qcom-console-image and
  qcom-minimal-image.
- Kernel config: `CONFIG_DEBUG_FS` not set, so the fair server cannot be
  switched off and SCHED_FIFO loops cannot starve the feeder (the SKIP line
  prints the debugfs reason).
- Hardware limit: `max_timeout` too short for a safe stall (the SKIP line
  prints `max_timeout`, timeout, pretimeout and the stall length). Not
  expected on qcom-wdt (31 or 32 s) with the defaults.
- Owner (FF04): another holder than PID 1 systemd, or `--release-systemd 0`.

## Usage

```sh
cd Runner/suites/Kernel/Baseport/Watchdog_Soft_Stall_Bark_Validation
./run.sh --timeout 20 --pretimeout 10 --priority 50 --feed-ms 1000 --release-systemd 1
```

| Option | Default | Purpose |
|---|---|---|
| `--timeout S` | 20 | timeout, 12..120, capped to `max_timeout` |
| `--pretimeout S` | 10 | pretimeout, 6..60, capped to timeout/2 |
| `--priority P` | 50 | SCHED_FIFO priority of the busy loops, 1..98 |
| `--feed-ms MS` | 1000 | feeder keepalive period, 200..2000 |
| `--release-systemd 0\|1` | 1 | hand a systemd `RuntimeWatchdogSec` hold over and back |

Needs root, python3, chrt and taskset.
