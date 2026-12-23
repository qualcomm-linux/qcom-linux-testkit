Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# Reboot_Mode_Entry_Validation

Validates that `reboot bootloader` or `reboot edl` takes the target into the
boot firmware's fastboot or EDL mode, instead of being dropped and rebooting
into Linux. The kernel passes the mode to a reboot-mode provider
(`drivers/power/reset/reboot-mode.c` and its PSCI, PMIC PON or NVMEM
back-ends), which records it for the boot firmware.

Each mode is its own test: `Reboot_Mode_Entry_Validation_Bootloader.yaml`
runs `--mode bootloader` and `Reboot_Mode_Entry_Validation_EDL.yaml` runs
`--mode edl`.

`--phase arm` (default):

- needs root, otherwise it reports SKIP;
- reports SKIP when no reboot-mode provider in the running device tree
  declares the mode;
- needs a provider that declares it to be bound to its driver and, when
  `/sys/class/reboot-mode` lists its modes, to have registered it. A declared
  but unbound or unregistered mode is SKIP, because the request cannot be
  made; the reason names the provider and why it is unbound, such as the
  `CONFIG_PSCI_REBOOT_MODE` state for the PSCI node or a deferred probe.
  `Reboot_Mode_Provider_Validation` reports that provider defect as its FAIL;
- writes a marker to the kernel log, after making the journal persistent
  (see below), records the boot and the pending reboot, and reports PASS.

`--phase trigger` runs after the arm result was published and runs
`reboot <mode>` in the foreground. It does nothing when the arm phase did not
pass or the target already reset, and keeps its own `-trigger.res` file, so
the published arm result stays intact. The YAML runs it as its last step.

The target then stays in fastboot or EDL until the lab power-cycles it.

`--phase verify` runs in the next Linux boot. It requires:

- a new boot ID;
- that the previous boot in the persistent journal is the armed boot, found by
  its marker. A later boot holding the marker means Linux booted in between,
  so the firmware ignored the mode: FAIL.

It reports SKIP when the journal keeps no earlier boot, with the journal
state the arm phase recorded. It also logs whether a pstore console record
holds the kernel's `Restarting system with command '<mode>'` message.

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
created `/var/log/journal` is left in place.

The target side cannot show that the firmware entered the mode, only that
Linux did not boot until the power cycle. The host confirms the mode itself,
for example from the console or the USB state of the target before the power
cycle.

## Job requirements

Any LAVA job that runs this definition, from this repository's CI, meta-qcom
lava-test-plans or a qcom-next pipeline, needs:

- the arm definition in a test action with a short timeout, about 5 minutes,
  and `skip: true`, because the test shell does not end after the reboot. The
  timeout must also leave an ignored request time to boot Linux, so the extra
  boot reaches the journal;
- then a boot that power-cycles the target, such as the login boot with
  `reset: true` or a `command: hard_reset` action;
- then the verify phase with `PHASE=verify` and the same `STATE_DIR`, on
  storage that persists across the reset.

## Usage

```sh
./run.sh --mode edl --phase arm
./run.sh --mode edl --phase trigger
# power-cycle the target
./run.sh --mode edl --phase verify
```

| Option | Default | Meaning |
|---|---|---|
| `--mode` | none | `bootloader` or `edl`, required |
| `--phase` | `arm` | `arm`, `trigger` or `verify` |
| `--state-dir` | `./results/<test>/state` | State shared by the phases |
| `--fallback-reboot` | `0` | `1` reboots normally when arm does not request the mode |

The YAML declares `testkit: reboot: mode: power-cycle`, which makes the LAVA
CI run the arm phase, power-cycle the target and run the verify phase.

Evidence is written to `./results/<test>/run-*` and the result to
`./<test>.res`, where `<test>` is `Reboot_Mode_Entry_Validation_Bootloader`
or `Reboot_Mode_Entry_Validation_EDL`.
