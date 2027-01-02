Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# DCC_Crash_Capture_Validation

Debug build validation of the Qualcomm Data Capture and Compare (DCC) hardware
crash trigger with two link lists (dual link) in the DCC SRAM.
**Destructive: resets the target (warm by default, cold or panic on
request).** Debug image only (`DEBUG_BUILD=1` merges `qcom_debug.config`,
which sets `CONFIG_QCOM_DCC` and `CONFIG_QCOM_DCC_DEV`); other images SKIP.
Run it on a fresh boot.

1. **arm** (`--phase arm`): finds the DCC debugfs interface and `/dev/dcc_sram`,
   saves the boot-default SRAM and the link list configuration. Lists enabled
   at boot come from the qcom-dcc-dev default configuration of the SoC; every
   probe enables them again and the first `dcc_enable` fills the whole SRAM
   with `0xde` before userspace runs, so the suite SKIPs here, before any
   reset. Otherwise it writes `config_reset`, programs two free lists (highest
   first; a list that another DCC owner locked is skipped and the next is tried) with
   `R <addr> 1 ahb` (default: the GCC GPLL0 mode register and the register 0x10
   above it, or `--address-a/--address-b`), enables both, checks `ready` and
   that the SRAM holds both address descriptors (`(addr >> 4)`, see
   `dcc_emit_read` in `drivers/misc/qcom-dcc.c`), fires a software trigger and
   records the words it stored. It then disables, resets, reprograms and
   enables both lists again, so the capture words hold the fill pattern when
   the board is reset.
2. **trigger** (`--phase trigger`): for a capture armed in the current boot
   whose reset was not requested yet, schedules the reset after
   `--reboot-delay` seconds and returns so the LAVA test action ends.
   `auto` and `warm` write `warm` to `/sys/kernel/reboot/mode` and reboot in
   order (`systemctl reboot`, else `reboot`), so the firmware is asked for a
   warm reset that keeps the DCC SRAM powered and the qcom_scm shutdown clears
   the download mode. `cold` writes `b` to `/proc/sysrq-trigger` with the
   default reboot mode (a PMIC hard reset on boards such as glymur-crd, which
   powers the SRAM down). `panic` sets `kernel.panic` and writes `c`; the panic
   prints `Kernel panic - not syncing`, which ends a LAVA job in the next boot
   action unless that action sets `ignore_kernel_messages`. The reboot mode
   read back is printed and kept in the state. When the arm phase ended SKIP
   or FAIL, the trigger step schedules a plain reboot instead, so the verify
   phase runs after a boot (as the LAVA reboot layout expects) and reports the
   arm result.
3. **verify** (`--phase verify`), after the boot: `boot_id` changed, no list
   was enabled by the probe in this boot, the SRAM still holds both
   descriptors at the armed word positions, and the capture words, which held
   the fill pattern at the reset, now hold data stored by the hardware
   trigger. The pstore records of the previous boot (`/sys/fs/pstore` and the
   newest systemd-pstore archive under `/var/lib/systemd/pstore`) are printed
   as reset evidence. After an arm SKIP or FAIL, verify reports that result.

## Verdicts

- PASS: both lists survived the reset and the hardware trigger stored both
  capture words.
- SKIP: no debug DCC kernel, debugfs, fewer than two lists, no GCC node, or
  lists enabled at boot by the qcom-dcc-dev default configuration (checked in
  arm before any reset, and again in verify for lists the probe enabled).
- FAIL: a list is rejected (a list locked by another DCC owner is skipped,
  fewer than two usable lists SKIP), ready is not Y, the software trigger
  fails, the re-arm did not refill the SRAM, the board did not reset, or after
  the reset the SRAM reads all zero, lost power (its fill pattern is gone; the
  message gives the fill counts, the bit distance to the power-up snapshot and
  the reboot mode), kept its fill but not the lists, or a capture word still
  holds the fill pattern.

## Image and SoC matrix

| Image | Ships DCC | Expected |
| --- | --- | --- |
| base, overlay, catchall, RT | no (`qcom_debug.config` not merged) | SKIP |
| debug, SoCs without a default DCC configuration in `qcom-dcc-dev.c` (glymur, kaanapali, hamoa) | yes (`CONFIG_QCOM_DCC=y`, `CONFIG_QCOM_DCC_DEV=y`) | PASS or FAIL |
| debug, SoCs with default lists (kodiak, lemans, monaco, talos and others in `qcom-dcc-dev.c`) | yes, but the probe refills the SRAM | SKIP in arm, before any capture (one plain reboot) |
| debug, SoCs missing from the `qcom-dcc-dev.c` SoC table (purwa, QCM2290/QRB2210) | no DCC device (`DCC: Invalid SoC ID`) | SKIP |
| debian, ubuntu, centos | not validated: native runs paused | - |

## Standalone usage

    ./run.sh --phase arm --state-dir /var/tmp/dcc_crash
    ./run.sh --phase trigger --state-dir /var/tmp/dcc_crash   # resets the target
    ./run.sh --phase verify --state-dir /var/tmp/dcc_crash    # after the boot
    # or run --phase auto after every boot

`--phase auto` verifies only when the trigger phase recorded a crash request
in the boot that armed the lists; an armed state whose trigger never ran is
discarded and a new run is armed. Freshness is decided by `boot_id`, never by
wall-clock age, because the target clock steps at time sync.

Options: `--trigger auto|warm|cold|panic` (auto is warm), `--address-a`, `--address-b`,
`--reboot-delay`, `--panic-timeout`, `--reboot-wait`.
Result: `DCC_Crash_Capture_Validation.res`.
