Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# Watchdog_Bite_Recovery_Under_Load

**DESTRUCTIVE.** The trigger phase hangs the kernel until the APPS hardware
watchdog resets the SoC. Run it only on a board reserved for destructive
tests, in a LAVA job of its own (`fresh_boot`).

## What it proves

The bite of Watchdog_Panic_Bite_Recovery_Validation, taken while the system
is busy: the sysrq panic (`kernel.panic=0`, download_mode and kdump off,
systemd as the feeder) hits while CPU, memory and storage I/O load run, and
a DSP workload where FastRPC works. Resetting in the middle of DMA, cache
and DSP traffic is the case in the field; the next boot must still come
back complete.

The arm phase starts, under the suite's results directory:

- with `stress-ng`: `--cpu <online CPUs>`, `--vm 2 --vm-bytes <--vm-percent>%`
  and `--hdd 1 --hdd-bytes <--io-mib>M`, bounded by `--timeout`;
- without it: one shell busy loop per CPU and a `dd` write loop of
  `--io-mib` MiB with `conv=fsync`;
- with `--dsp auto` (default) or `1`: a `fastrpc_test` loop on the compute
  DSP, else the audio DSP, after one probe run passes. With `auto`, a probe
  that fails is only logged (FastRPC_Runtime_Validation owns that failure)
  and the bite runs without a DSP workload; with `1` it is a FAIL.

Every load stops by itself at a `/proc/uptime` deadline, 120 s after the
planned panic. Just before the panic the trigger checks every load process
is still alive and records it.

Unlike stress runs that switch `RuntimeWatchdogSec` off so the load cannot
cause a bite (Canonical Checkbox `stress_ng_watchdog.py`), systemd keeps
feeding the watchdog here: the bite after the panic is the test. A load that
starves systemd so the watchdog bites before the panic leaves no trigger
record and FAILs as a reset before the trigger ran.

The verify phase checks the load was running at the panic, then every check
of Watchdog_Panic_Bite_Recovery_Validation: new boot, `WDIOF_CARDRESET`,
pstore panic without `Rebooting in`, reset time, watchdog registered again
and held by PID 1, every remote processor back with its rpmsg channels,
QRTR services and FastRPC nodes, no newly failed unit, no new
remoteproc/PIL/SCM failure line, download_mode at the boot default. Its
functional baseline at nominal load is Watchdog_Panic_Bite_Recovery_Validation.

## Applicability per image

| Component | Source | base | overlay |
|---|---|---|---|
| qcom-wdt driver, sysrq | kernel defconfig: `CONFIG_QCOM_WDT=m`, `CONFIG_MAGIC_SYSRQ=y` | yes | yes |
| `stress-ng` | meta-qcom-distro `packagegroup-qcom-utilities.bb` `RDEPENDS:${PN}-profile-utils`: `stress-ng`, included by `qcom-console-image.bb` (and so by the multimedia images) | yes | yes |
| `fastrpc_test` | meta-qcom-distro `packagegroup-qcom-test-pkgs.bb`: `fastrpc-tests`, included by `qcom-multimedia-image.bb` | installed | installed |
| systemd feeder | meta-qcom-distro `qcom-base.inc`: `WATCHDOG_RUNTIME_SEC:pn-systemd = "30"` | yes | yes |
| SDI disabled at boot | meta-qcom `ci/performance.yml` removes `qcom_scm.download_mode=1` | performance build only | performance build only |

The DSP workload is FastRPC coverage, which is validated on the overlay
image; on the base image `--dsp auto` bites with the CPU, memory and I/O
load when the DSP probe does not pass.

## Expected SKIPs

- **Policy, SDI enabled (FF16):** as in Watchdog_Panic_Bite_Recovery_Validation
  (qualcomm-linux/kernel#1773); `--allow-sdi 1` bites anyway.
- **Owner (FF04):** another process than PID 1 holds the watchdog.
- **Absent hardware:** no watchdog described at all.

## Usage

```sh
cd Runner/suites/Kernel/Stress/Watchdog_Bite_Recovery_Under_Load
./run.sh --phase arm --state-dir /var/lib/wdt-load
./run.sh --phase trigger --state-dir /var/lib/wdt-load
# the target hangs under load, the watchdog resets it; log in again, then:
./run.sh --phase verify --state-dir /var/lib/wdt-load
```

Options (`--help`): `--vm-percent` (15, 1..40), `--io-mib` (64), `--dsp`
(auto), `--bin-dir` (/usr/bin), `--delay` (15), `--watchdog` (auto),
`--feeder-seconds` (30), `--allow-sdi` (0), `--recovery-timeout` (180),
`--fallback-reboot` (1).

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
