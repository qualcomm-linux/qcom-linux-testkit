Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# Warm_Reboot_Cycle_Validation

Validates an orderly reboot through the kernel restart path: a requested
reboot must shut the system down without a crash, reset the target and boot
Linux again.

The test reboots the target, so it runs in two phases that share one state
directory (`--state-dir`, which must survive the reboot).

`--phase arm` (default) needs root. It writes a unique marker to the kernel
log, records the boot ID, uptime, command line and pstore records, reports
PASS and then, `--delay` seconds later, requests `systemctl reboot` (or
`reboot`) from a detached process. When the orderly reboot did not happen
within 90 seconds, the process forces one with `echo b > /proc/sysrq-trigger`.
With the `efi_pstore` backend (the registered backend the kernel log names,
or `/sys/module/pstore/parameters/backend` when the boot's kernel log no
longer reaches the boot banner) it also
writes a testkit probe UEFI variable, with the attributes efi_pstore uses, to
learn whether the variable store keeps runtime writes across the reset.

The verify phase reads the armed boot's kernel log from the journal, so the
arm phase makes the journal persistent before it writes its marker: it creates
`/var/log/journal` when it is missing, runs `journalctl --flush`, writes the
marker and runs `journalctl --sync`. On images whose `/var/log` is a RAM
filesystem (Yocto links it into a tmpfs `/var/volatile`), it binds
`<state-dir>/journal` on `/var/log/journal` through a mount unit in
`/etc/systemd/system`, so the following boots keep their journal there too.
The filesystem of the directory that holds `/var/log/journal` decides as
well, because the bind of an earlier reset suite in the same boot makes the
journal directory itself look persistent; the unit is restarted for this
state directory and the bind is checked before the marker is written. The
unit only mounts while `<state-dir>/journal` exists
(`ConditionPathIsDirectory`). The verify phase removes that unit, and so does
an arm phase that did not trigger its reset; the bind ends with that boot. A
created `/var/log/journal` is left in place. The image owns the journal mount
when the unit file exists without the testkit header line, when systemd loads
the unit from another file, or when `/var/log/journal` is already a mount of
something other than a testkit state directory journal. Nothing is bound
then, the log says why, and the journal is used as the image keeps it. Only a
unit file with the testkit header is ever removed.

`--phase verify`, in the next boot:

- requires a new boot ID;
- when the journal's previous boot holds the marker, checks its log after
  the marker: FAIL for a panic, oops or BUG, even when the restart was still
  reached, then PASS for `reboot: Restarting system`, and otherwise PASS for
  a shutdown journald recorded without a crash (the restart message is often
  written after journald stops). Faults before the marker are not part of
  the requested shutdown and are ignored;
- fails when pstore holds a crash record (`dmesg-<backend>-<id>`, or
  systemd-pstore's `dmesg.txt`) with the marker, which means the rebooted
  boot crashed; the console record a clean reboot leaves does not count. No
  record is a PASS when a pstore backend is registered and, for
  `efi_pstore`, the probe variable survived the reset; when the probe is gone
  the variable store keeps no runtime writes, so the missing record proves
  nothing and is only logged, as it is for a ramoops backend that keeps no
  crash dump records (`record_size` 0). The probe is deleted, also when the
  phase ends early.

Reboot mode requests (`reboot bootloader`, `reboot edl` and similar) are not
tested here: they leave the target in boot firmware, where Linux cannot check
the result. `Reboot_Mode_Provider_Validation` checks that the modes are
registered.

## Usage

```sh
./run.sh --phase arm
# wait for the target to boot again, then from the same directory:
./run.sh --phase verify
```

| Option | Default | Meaning |
|---|---|---|
| `--phase` | `arm` | `arm` or `verify` |
| `--state-dir` | `./results/Warm_Reboot_Cycle_Validation/state` | State shared by both phases |
| `--delay` | `15` | Seconds between the arm result and the reboot |
| `--fallback-reboot` | `1` | `1` still reboots when arm SKIPs or FAILs |

The YAML declares `testkit: reboot: mode: warm`, which makes the LAVA CI run
the arm phase, wait for the target to boot again without a power reset and run
the verify phase with the same `STATE_DIR`.

Evidence is written to `./results/Warm_Reboot_Cycle_Validation/run-*` and the
result to `./Warm_Reboot_Cycle_Validation.res`.

## Image applicability

Traced at meta-qcom 57fe715f and meta-qcom-distro 6e214da. Every image runs
the linux-qcom 6.18 kernel (`recipes-kernel/linux/linux-qcom_6.18.bb`, SRCREV
76cf458b). It is configured from `defconfig`, `kernel/configs/hardening.config`,
`arch/arm64/configs/prune.config` and `arch/arm64/configs/qcom.config`. Two
builds add fragments:

- debug (`ci/debug.yml`, `DEBUG_BUILD = "1"`): `kernel/configs/debug.config`
  and `arch/arm64/configs/qcom_debug.config`;
- RT (`linux-qcom-rt_6.18.bb`): `arch/arm64/configs/rt.config`.

The base image is `qcom-multimedia-image`. The overlay image is
`qcom-multimedia-proprietary-image`, which does `require
qcom-multimedia-image.bb`, so userspace is the same on both. The distro sets
`INIT_MANAGER = "systemd"` in `conf/distro/include/qcom-base.inc`.

| Image | Verdict | Packaging |
|---|---|---|
| base | runs | `systemctl`, `journalctl` and `systemd-escape` from systemd (`INIT_MANAGER = "systemd"`); the kernel reboot path is built in |
| overlay | runs | as base |
| debug | runs | as base |
| RT | runs | as base |
