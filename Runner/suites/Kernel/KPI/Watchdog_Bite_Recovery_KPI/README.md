Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# Watchdog_Bite_Recovery_KPI

**DESTRUCTIVE.** The APPS hardware watchdog resets the SoC. Run it only on a
board reserved for destructive tests, in a LAVA job of its own
(`fresh_boot`).

## What it measures

The bite comes from a stopped feeder, as in
Watchdog_Feeder_Stop_Bite_Recovery_Validation with the noop governor:
systemd releases the watchdog, the test pings it once and closes it without
the magic character, so the kernel stays alive and logs the bark. Measured,
into `kpi.csv` (`metric,value,unit,goal,note`) and the console:

| Metric | Source |
|---|---|
| `bark_delay` (ms), `bark_error` (ms) | kernel times of `watchdogN: watchdog did not stop!` (the last ping, in `watchdog_release`) and `watchdogN: pretimeout event` (noop governor), against `timeout - pretimeout`, which qcom-wdt programs as the bark time. The trigger keeps these lines on storage until the bite. |
| `last_ping_to_boot` (s) | wall clock from the close to the start of the next kernel: the bite plus firmware and boot loader. Only when the clock was synchronized at the close and is now, else logged as not measurable with the reason; whole seconds. |
| `remoteproc_<name>_boot_to_up` (s) | kernel time of `remote processor <name> is now up` (or `attached`) in this boot, for every remote processor that ran before the bite (`drivers/remoteproc/remoteproc_core.c`) |
| `remoteproc_<name>_start_to_up` (ms) | from `powering up <name>` to `is now up` |
| `rpmsg_<name>_boot_to_ready`, `qrtr_boot_to_ready`, `fastrpc_boot_to_ready` (s) | first sample, in this boot, with every rpmsg channel of that remote processor, every QRTR service (service, version, instance, node) and every FastRPC node it had before the bite |

The rpmsg, QRTR and FastRPC items have no kernel message, so the arm phase
installs `testkit-wdtbite-timeline.service` in `/etc/systemd/system` (first
line marks it as testkit's; the verify phase removes it). It starts right
after the local file systems are mounted and samples every 0.5 s until
everything is back or the boot is `--timeline-seconds` old. A value equal
to the first sample is an upper bound and is noted so.

The verify phase also checks a new boot, `WDIOF_CARDRESET` where
advertised, the reset time against `timeout - 1` s, and the watchdog
registered again with its settings. FAIL when a measurement could not be
taken in an applicable boot (no bark line with a pretimeout, a remote
processor that never came up, an item not back within
`--timeline-seconds`, the timeline unit not run) or a goal is exceeded.
Without goals the values are reported only. Its functional baseline is
Watchdog_Feeder_Stop_Bite_Recovery_Validation.

## Applicability per image

| Component | Source | base | overlay |
|---|---|---|---|
| qcom-wdt driver, noop governor | kernel defconfig `CONFIG_QCOM_WDT=m`; `qcom.config` `CONFIG_WATCHDOG_PRETIMEOUT_GOV_NOOP=y`, `CONFIG_WATCHDOG_SYSFS=y` | yes | yes |
| systemd holds the watchdog | meta-qcom-distro `qcom-base.inc`: `WATCHDOG_RUNTIME_SEC:pn-systemd = "30"` | yes | yes |
| SDI disabled at boot | meta-qcom `ci/performance.yml` removes `qcom_scm.download_mode=1` that `ci/base.yml` appends | performance build only | performance build only |

## Expected SKIPs

- **Policy, SDI enabled (FF16):** as in Watchdog_Panic_Bite_Recovery_Validation
  (qualcomm-linux/kernel#1773); `--allow-sdi 1` bites anyway.
- **Owner (FF04):** the watchdog is held by another process than systemd, or
  systemd cannot release it.
- **Absent capability:** `nowayout=1`. Without a pretimeout there is no
  bark to time; the other metrics are still measured.
- **Absent hardware:** no watchdog described at all.

## Usage

```sh
cd Runner/suites/Kernel/KPI/Watchdog_Bite_Recovery_KPI
./run.sh --phase arm --state-dir /var/lib/wdt-kpi
./run.sh --phase trigger --state-dir /var/lib/wdt-kpi
# the watchdog resets the target; log in again, then:
./run.sh --phase verify --state-dir /var/lib/wdt-kpi
cat results/Watchdog_Bite_Recovery_KPI/*/kpi.csv
```

Options (`--help`): `--delay` (15), `--watchdog` (auto), `--allow-sdi` (0),
`--timeline-seconds` (240), optional goals `--max-bark-error-ms`,
`--max-reset-seconds`, `--max-remoteproc-seconds`, `--max-ready-seconds`,
and `--fallback-reboot` (1).

In LAVA the YAML declares `testkit: reboot: {mode: warm}` and runs as an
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
