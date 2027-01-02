Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# Watchdog_Soft_Stall_Bite_Recovery_Validation

**DESTRUCTIVE.** The APPS hardware watchdog resets the SoC. Run it only on a
board reserved for destructive tests, in a LAVA job of its own
(`fresh_boot`).

## What it proves

A user space stall, not a kernel failure, must also end in a bite and a
complete recovery. The kernel stays alive, but one SCHED_FIFO busy loop per
online CPU, with RT throttling switched off (`kernel.sched_rt_runtime_us`
set to -1 and restored by the trigger), starves every SCHED_OTHER task,
systemd and its watchdog pings among them. Since Linux 6.12 the fair
deadline server (`/sys/kernel/debug/sched/fair_server/cpu<N>/runtime`)
still runs SCHED_OTHER tasks for part of every period under SCHED_FIFO
load, so the trigger sets its runtime to 0 on every online CPU as well and
restores it after the stall. With the noop pretimeout governor the bark is
only logged, then the watchdog bites.

The loops end by themselves at a `/proc/uptime` deadline (`--stall-seconds`,
default three times the watchdog timeout, which must be longer than the
timeout). A watchdog that does not bite therefore gives the target back, and
the trigger reboots it, so the verify phase runs and fails.

The verify phase checks:

- a new boot ID and `WDIOF_CARDRESET` where the driver advertises it;
- the armed boot's journal ends after the trigger mark (`watchdog bite
  trigger SCHED_FIFO ...`) without `Kernel panic`, and pstore holds no crash
  record, so the kernel did not panic;
- with a pretimeout, the bark (`pretimeout event`) in a pstore console
  record when the backend keeps console records (ramoops); journald is
  starved during the stall, so the journal cannot show it;
- by the wall clock (when synchronized), the new boot started no earlier
  than the first moment a bite can come;
- the recovery checks of Watchdog_Panic_Bite_Recovery_Validation: watchdog
  registered again with its timeout, pretimeout, governor and holder; every
  remote processor running before running again with its rpmsg channels,
  QRTR services and FastRPC nodes; no newly failed unit; no new
  remoteproc/PIL/SCM failure line; download_mode back at the boot default.

RT throttling off with busy loops starves RCU and per-CPU kernel threads as
well; RCU stall warnings during the stall are expected and not judged.

## Applicability per image

| Component | Source | base | overlay |
|---|---|---|---|
| qcom-wdt driver, noop governor | kernel defconfig `CONFIG_QCOM_WDT=m`; `qcom.config` `CONFIG_WATCHDOG_PRETIMEOUT_GOV_NOOP=y` | yes | yes |
| `chrt`, `taskset` | meta-qcom-distro `packagegroup-qcom-test-pkgs.bb`: `util-linux`, included by `qcom-multimedia-image.bb` | yes | yes |
| systemd feeder | meta-qcom-distro `qcom-base.inc`: `WATCHDOG_RUNTIME_SEC:pn-systemd = "30"` | yes | yes |
| SDI disabled at boot | meta-qcom `ci/performance.yml` removes `qcom_scm.download_mode=1` | performance build only | performance build only |

## Expected SKIPs

- **Policy, SDI enabled (FF16):** as in Watchdog_Panic_Bite_Recovery_Validation
  (qualcomm-linux/kernel#1773); `--allow-sdi 1` bites anyway.
- **Owner (FF04):** another process than PID 1 holds the watchdog.
- **Absent hardware:** no watchdog described at all.
- **Kernel config:** debugfs is not available (`CONFIG_DEBUG_FS` off), so
  the fair deadline server cannot be switched off for the stall.
- **pstore:** the bark console check needs a backend that keeps console
  records.

## Usage

```sh
cd Runner/suites/Kernel/Baseport/Watchdog_Soft_Stall_Bite_Recovery_Validation
./run.sh --phase arm --state-dir /var/lib/wdt-state
./run.sh --phase trigger --state-dir /var/lib/wdt-state
# every CPU stalls, the watchdog resets the target; log in again, then:
./run.sh --phase verify --state-dir /var/lib/wdt-state
```

Options (`--help`): `--delay` (15), `--watchdog` (auto),
`--feeder-seconds` (30), `--stall-priority` (1), `--stall-seconds`
(0 = three times the timeout), `--allow-sdi` (0), `--recovery-timeout`
(180), `--fallback-reboot` (1).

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
