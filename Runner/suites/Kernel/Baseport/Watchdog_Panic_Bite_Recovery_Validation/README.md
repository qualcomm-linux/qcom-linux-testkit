Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# Watchdog_Panic_Bite_Recovery_Validation

**DESTRUCTIVE.** The trigger phase hangs the kernel until the APPS hardware
watchdog resets the SoC. Run it only on a board reserved for destructive
tests, in a LAVA job of its own (`fresh_boot`).

## What it proves

A kernel that stops (a sysrq panic with `kernel.panic=0`, so the kernel never
restarts itself) also stops the systemd watchdog feeder. The APPS watchdog
must then bite and reset the SoC, and the next boot must come back complete:

- a new boot ID, not a reboot by the test's fallback;
- `bootstatus` has `WDIOF_CARDRESET` (0x20) when the driver advertises it in
  `options` (qcom-wdt reads it from `WDT_STS` in `qcom_wdt_probe`);
- the pstore crash record holds the panic and no `Rebooting in`, so the
  panic did not restart the kernel;
- by the wall clock, when it was synchronized at the trigger and is now, the
  new boot started no earlier than the first moment the watchdog can bite
  (systemd pings every `(timeout - pretimeout) / 2` seconds);
- the watchdog registers again with the timeout, pretimeout and pretimeout
  governor it had before the arm phase, and PID 1 holds it again;
- within `--recovery-timeout` seconds every remote processor that was
  running before is running again, with its rpmsg channels, every QRTR
  service (by service, version, instance and node) and every FastRPC node;
- no unit failed that had not failed before, and the boot logged no
  remoteproc, PIL, SCM, GLINK, QRTR or FastRPC failure line that the armed
  boot did not log;
- `download_mode` is back at its boot default and a crash kernel that was
  loaded is loaded again.

A hung board (no next boot) leaves the verify phase unrun, which LAVA
reports as a FAIL. A lab power cycle or a kernel restart fails the
`WDIOF_CARDRESET` and reset time checks.

This follows the Canonical Checkbox `watchdog/trigger-system-reset-auto` and
`watchdog/post-trigger-system-reset-auto` jobs (providers/base/units/watchdog)
and the Dragonwing post-check, which requires no failed unit and prints the
last 50 journal lines of each; here a unit counts only when it had not
failed before the bite. The bite evidence and the subsystem recovery checks
are added.

## How it works

`--phase arm` (default):

1. needs root and a writable `/proc/sysrq-trigger` (SKIP otherwise);
2. selects the watchdog (`--watchdog`: the only one, or the one systemd
   holds); a device tree watchdog that did not register is a FAIL. The
   provider is whatever registered at runtime: qcom-wdt for an APSS
   watchdog node in the device tree, or gunyah-wdt, which qcom_scm
   registers when the Gunyah hypervisor owns the watchdog and the device
   tree has none. gunyah-wdt advertises neither `WDIOF_CARDRESET` nor a
   pretimeout, so those checks are logged as not applicable there;
3. makes PID 1 the feeder: when nobody holds the watchdog and
   `RuntimeWatchdogUSec` is 0, sets it to `--feeder-seconds` for this boot
   only; another holder is a SKIP (it owns the watchdog);
4. waits up to 60 s for remote processors in transition, records every
   remoteproc, rpmsg channel, QRTR service, FastRPC node and failed unit,
   and this boot's remoteproc/PIL/SCM failure lines;
5. sets `download_mode` off and reads the SDI state (see Expected SKIPs);
6. unloads a crash kernel, sets `kernel.panic=0`, makes the journal
   persistent when it is not, writes a marker to the kernel log and arms the
   UEFI variable probe when pstore uses `efi_pstore`;
7. records the panic and reports PASS. `--phase trigger`, the next YAML
   step, panics the kernel `--delay` seconds after it starts, in the
   foreground or detached (see below).
   The watchdog bites `timeout` seconds after the last ping at the latest.

`--phase verify` runs in the next boot from the same directory and
`--state-dir`, and records every check above.

## Applicability per image

| Component | Source | base | overlay |
|---|---|---|---|
| qcom-wdt driver | kernel `arch/arm64/configs/defconfig`: `CONFIG_QCOM_WDT=m` | yes | yes |
| pretimeout governors, sysfs | kernel `arch/arm64/configs/qcom.config`: `CONFIG_WATCHDOG_PRETIMEOUT_GOV=y`, `CONFIG_WATCHDOG_PRETIMEOUT_DEFAULT_GOV_PANIC=y`, `CONFIG_WATCHDOG_SYSFS=y` | yes | yes |
| sysrq | kernel defconfig: `CONFIG_MAGIC_SYSRQ=y` | yes | yes |
| systemd feeder | meta-qcom-distro `conf/distro/include/qcom-base.inc`: `WATCHDOG_RUNTIME_SEC:pn-systemd = "30"` | yes | yes |
| SDI disabled at boot | meta-qcom `ci/base.yml`: `KERNEL_CMDLINE_EXTRA:append = " qcom_scm.download_mode=1"`; `ci/performance.yml`: `KERNEL_CMDLINE_EXTRA:remove = "qcom_scm.download_mode=1"` | performance build only | performance build only |

The base and overlay multimedia images ship the same watchdog stack. The
default build boots with `qcom_scm.download_mode=1`, which leaves SDI enabled
for the whole boot: run the suite on the performance build
(`distro=performance` in the PR workflow) for a bite that resets.

## Expected SKIPs

- **Policy, SDI enabled (FF16):** the arm phase SKIPs when SDI stays at the
  firmware default, for example on builds that boot with
  `qcom_scm.download_mode=1`. qcom_scm disables SDI only at probe, when the
  boot download mode is off or the device tree has `qcom,sdi-enabled`
  (`drivers/firmware/qcom/qcom_scm.c`), so a later `download_mode=0` write
  does not disable it, and a bite then goes through the secure debug image
  and can stay in RAM dump mode (qualcomm-linux/kernel#1773). Pass
  `--allow-sdi 1` to bite anyway.
- **Owner (FF04):** another process than PID 1 holds the watchdog.
- **Absent hardware:** no watchdog in the device tree and none from the
  hypervisor (`gunyah-wdt`).
- **pstore:** no registered backend, or a backend that keeps no crash dump
  records, for the pstore check only.

## Usage

Standalone, as root, from a directory that survives the reset:

```sh
cd Runner/suites/Kernel/Baseport/Watchdog_Panic_Bite_Recovery_Validation
./run.sh --phase arm --state-dir /var/lib/wdt-state
./run.sh --phase trigger --state-dir /var/lib/wdt-state
# the target hangs, the watchdog resets it; log in again, then:
./run.sh --phase verify --state-dir /var/lib/wdt-state
cat Watchdog_Panic_Bite_Recovery_Validation.res
```

Options (`./run.sh --help`): `--delay` (15), `--watchdog` (auto),
`--feeder-seconds` (30), `--allow-sdi` (0), `--recovery-timeout` (180),
`--fallback-reboot` (1: reboot when the arm phase does not trigger the
bite, so a job waiting for the next boot continues).

In LAVA the YAML declares `testkit: reboot: {mode: warm}`; the Testkit PR
controller runs the arm phase, waits for the next login and runs the verify
phase. Other LAVA jobs run the same YAML with `PHASE=arm`, a login boot and
`PHASE=verify`, with a persistent `STATE_DIR`.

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

Evidence is kept under `results/Watchdog_Panic_Bite_Recovery_Validation/`
in the working directory; every check and its data are printed to the
console.
