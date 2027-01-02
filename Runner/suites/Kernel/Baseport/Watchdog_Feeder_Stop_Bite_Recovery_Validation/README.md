Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# Watchdog_Feeder_Stop_Bite_Recovery_Validation

**DESTRUCTIVE.** The APPS hardware watchdog resets the SoC. Run it only on a
board reserved for destructive tests, in a LAVA job of its own
(`fresh_boot`).

## What it proves

The kernel stays healthy and only the feeder goes away: the test has systemd
release the watchdog, opens `/dev/watchdogN`, pings it once and closes it
without the magic character. `watchdog_release()` in
`drivers/watchdog/watchdog_dev.c` then logs `watchdog did not stop!`, pings
once more and leaves the hardware running with nobody feeding it
(Documentation/watchdog/watchdog-api.rst, "Magic Close"). qcom-wdt barks
`timeout - pretimeout` seconds after that ping and bites at `timeout`
(`drivers/watchdog/qcom-wdt.c`). The variants differ in the pretimeout
governor at the bark:

| YAML | Governor | Expected before the bite |
|---|---|---|
| `Watchdog_Feeder_Stop_Bite_Recovery_Validation.yaml` | noop | `watchdog did not stop!`, `watchdogN: pretimeout event`, no kernel panic, no pstore crash record |
| `Watchdog_Feeder_Stop_Bite_Recovery_Validation_Panic_Governor.yaml` | panic (`kernel.panic=0`) | `watchdog did not stop!`, a pstore crash record with `watchdog pretimeout event` and without `Rebooting in` or a sysrq crash |

The panic variant publishes its result as
`Watchdog_Feeder_Stop_Bite_Recovery_Validation_Panic_Governor`. Without a
pretimeout (for example `gunyah-wdt`) the noop variant expects only the
`did not stop` line and the panic variant SKIPs.

After the reset both check the same recovery as
Watchdog_Panic_Bite_Recovery_Validation: a new boot, `WDIOF_CARDRESET` where
advertised, a new boot no earlier than `timeout - 1` seconds after the close
by the wall clock (when it was synchronized), the watchdog registered again
with its timeout, pretimeout and default governor and held by PID 1, every
remote processor running before running again with its rpmsg channels, QRTR
services and FastRPC nodes, no newly failed unit and no new
remoteproc/PIL/SCM failure line.

The kernel lines before the bite come from the armed boot's journal and from
a copy the trigger keeps on storage until the bite, since the journal can
lose the last second.

## Applicability per image

| Component | Source | base | overlay |
|---|---|---|---|
| qcom-wdt driver | kernel defconfig: `CONFIG_QCOM_WDT=m` | yes | yes |
| noop and panic governors | kernel `qcom.config`: `CONFIG_WATCHDOG_PRETIMEOUT_GOV_NOOP=y`, `CONFIG_WATCHDOG_PRETIMEOUT_GOV_PANIC=y`, `CONFIG_WATCHDOG_SYSFS=y` | yes | yes |
| systemd holds the watchdog | meta-qcom-distro `qcom-base.inc`: `WATCHDOG_RUNTIME_SEC:pn-systemd = "30"` | yes | yes |
| SDI disabled at boot | meta-qcom `ci/performance.yml` removes `qcom_scm.download_mode=1` that `ci/base.yml` appends | performance build only | performance build only |

## Expected SKIPs

- **Policy, SDI enabled (FF16):** as in Watchdog_Panic_Bite_Recovery_Validation
  (qualcomm-linux/kernel#1773); `--allow-sdi 1` bites anyway.
- **Owner (FF04):** the watchdog is held by another process than systemd, or
  systemd cannot release it.
- **Absent capability:** `nowayout=1`; for the panic variant, no pretimeout.
- **Absent hardware:** no watchdog described at all.

## Usage

```sh
cd Runner/suites/Kernel/Baseport/Watchdog_Feeder_Stop_Bite_Recovery_Validation
./run.sh --phase arm --governor noop --state-dir /var/lib/wdt-state
./run.sh --phase trigger --state-dir /var/lib/wdt-state
# the watchdog resets the target; log in again, then:
./run.sh --phase verify --governor noop --state-dir /var/lib/wdt-state
```

Use `--governor panic` for the panic variant, in both phases. Options
(`--help`): `--delay` (15), `--watchdog` (auto), `--allow-sdi` (0),
`--recovery-timeout` (180), `--fallback-reboot` (1). The watchdog is bitten
with the timeout systemd configured; the test does not change it.

In LAVA each YAML declares `testkit: reboot: {mode: warm}` and runs as an
arm phase, a login boot and a verify phase with a persistent `STATE_DIR`.

The YAML's last step runs `--phase trigger`, after the arm result was sent.
It times the reset so that the job's next boot step sees the new boot, which
depends on the console log level in `/proc/cmdline` (`quiet`, `debug`,
`loglevel=`):

- on a quiet console (level 5 or lower, for example the performance build)
  the boot step cannot wait for a kernel banner and takes the first shell
  prompt it finds, so the bite runs in the foreground, inside the arm test
  action;
- otherwise the boot step waits for the kernel banner, so the bite runs
  detached and starts `--delay` seconds later, after the arm test action
  ended.

When the arm phase did not arm the bite, `--phase trigger` reboots the
target instead on a console with the kernel banner (`--fallback-reboot 1`),
and does nothing on a quiet one, where the boot step finds the running shell.
