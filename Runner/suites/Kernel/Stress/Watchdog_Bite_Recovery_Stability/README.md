Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# Watchdog_Bite_Recovery_Stability

**DESTRUCTIVE.** Every armed boot hangs until the APPS hardware watchdog
resets the SoC, `--cycles` times in a row. Run it only on a board reserved
for destructive tests, in a LAVA job of its own (`fresh_boot`).

## What it proves

The bite of Watchdog_Panic_Bite_Recovery_Validation (a sysrq panic with
`kernel.panic=0`, download_mode and kdump off, systemd as the feeder) is
repeated `--cycles` times (default 5). Every cycle must pass all of that
suite's checks against the boot before it: new boot, `WDIOF_CARDRESET`,
pstore panic without `Rebooting in`, reset time, watchdog registered again
and held by PID 1, every remote processor back with its rpmsg channels,
QRTR services and FastRPC nodes, no newly failed unit, no new
remoteproc/PIL/SCM failure line, download_mode at the boot default.

From cycle 2 on it also compares the boot with cycle 1's baseline, so a loss
that grows a little per cycle shows even when each cycle looks like the one
before it:

- no remote processor, rpmsg channel, QRTR service or FastRPC node of
  cycle 1 is missing, and no unit failed that had not failed then;
- the watchdog has cycle 1's identity, timeout, pretimeout, governor,
  nowayout and holder (no stale watchdog state).

The first failing cycle ends the cycling. The remaining cycles report
`did not run: cycling stopped after cycle k` with cycle k's reason (SKIP
when cycle k SKIPped, FAIL otherwise), and with `--fallback-reboot 1` each
reboots the target, so a job that waits for every boot still finishes.

## How it works

Every cycle keeps its state in `<state-dir>/cycle-<k>`:

- `--phase arm` removes the cycles of an earlier run, arms cycle 1 and
  reports PASS before the panic;
- each `--phase verify` judges the highest cycle with state, stores its
  verdict and, when it passed and cycles remain, arms the next cycle on the
  same watchdog and reports that too before the panic. The cycle count is
  the one the arm phase stored.
- `--phase trigger`, run after each of them, panics for the cycle armed
  last, or reboots when cycling stopped before the last cycle (see below
  for the timing).

After the last cycle the verdict of every cycle is printed.

## Applicability per image

The same as Watchdog_Panic_Bite_Recovery_Validation:

| Component | Source | base | overlay |
|---|---|---|---|
| qcom-wdt driver | kernel defconfig: `CONFIG_QCOM_WDT=m` | yes | yes |
| sysrq | kernel defconfig: `CONFIG_MAGIC_SYSRQ=y` | yes | yes |
| systemd feeder | meta-qcom-distro `qcom-base.inc`: `WATCHDOG_RUNTIME_SEC:pn-systemd = "30"` | yes | yes |
| SDI disabled at boot | meta-qcom `ci/performance.yml` removes `qcom_scm.download_mode=1` that `ci/base.yml` appends | performance build only | performance build only |

## Expected SKIPs

- **Policy, SDI enabled (FF16):** cycle 1 SKIPs when SDI stays at the
  firmware default (qualcomm-linux/kernel#1773), and so do the cycles after
  it; `--allow-sdi 1` bites anyway.
- **Owner (FF04):** another process than PID 1 holds the watchdog.
- **Absent hardware:** no watchdog described at all.

## Usage

Standalone, as root, from a directory that survives the resets:

```sh
cd Runner/suites/Kernel/Stress/Watchdog_Bite_Recovery_Stability
./run.sh --phase arm --cycles 5 --state-dir /var/lib/wdt-stability
./run.sh --phase trigger --state-dir /var/lib/wdt-stability
# after every reset, log in and run, 5 times in all:
./run.sh --phase verify --state-dir /var/lib/wdt-stability
./run.sh --phase trigger --state-dir /var/lib/wdt-stability
```

Options (`--help`): `--cycles` (5, 1..20), `--delay` (15), `--watchdog`
(auto), `--feeder-seconds` (30), `--allow-sdi` (0), `--recovery-timeout`
(180), `--fallback-reboot` (1).

In LAVA the YAML declares `testkit: reboot: {mode: warm, cycles: CYCLES}`:
the Testkit PR controller runs the arm phase, then `CYCLES` times a login
boot and a verify phase. Every verify phase but the last arms the next
bite, so its timeout may be skipped like the arm phase's. Other LAVA jobs
use the same layout: one `PHASE=arm` test, then `CYCLES` pairs of a login
boot and a `PHASE=verify` test, all with the same persistent `STATE_DIR`.

The YAML's last step runs `--phase trigger`, after each arm and verify result
was sent. It panics for the cycle armed last, timed so that the job's next
boot step sees the new boot, which depends on the console log level in
`/proc/cmdline` (`quiet`, `debug`, `loglevel=`):

- on a quiet console (level 5 or lower, for example the performance build)
  the boot step cannot wait for a kernel banner and takes the first shell
  prompt it finds, so the panic runs in the foreground, inside that test
  action;
- otherwise the boot step waits for the kernel banner, so the panic runs
  detached and starts `--delay` seconds later, after the test action ended.

When cycling stopped early, or the arm phase did not arm cycle 1,
`--phase trigger` reboots the target instead on a console with the kernel
banner (`--fallback-reboot 1`), so the remaining verify phases report the
stop; on a quiet console it does nothing, because the boot step finds the
running shell. After the last cycle it does nothing.
