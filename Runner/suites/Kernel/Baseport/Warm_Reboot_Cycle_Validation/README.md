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

`--phase verify`, in the next boot:

- requires a new boot ID;
- when the journal is persistent and its previous boot holds the marker,
  requires that boot to end in `reboot: Restarting system` and fails on a
  panic or oops in it; this message is often written after journald stops,
  so its absence is only logged;
- fails when pstore holds a record with the marker, which means the
  rebooted boot crashed, and otherwise reports PASS when a pstore backend is
  registered.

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
