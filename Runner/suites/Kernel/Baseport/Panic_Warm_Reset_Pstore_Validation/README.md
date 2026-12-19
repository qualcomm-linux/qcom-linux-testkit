Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# Panic_Warm_Reset_Pstore_Validation

Validates recovery from a kernel panic: with crash dumps disabled, a panic
must warm reset the target back into Linux, and the panic must be recorded in
the persistent store (pstore).

The test resets the target, so it runs in two phases that share one state
directory (`--state-dir`, which must survive the reset).

`--phase arm` (default):

- needs root, a writable `/proc/sysrq-trigger` and the qcom_scm
  `download_mode` parameter, otherwise it reports SKIP;
- sets `download_mode=off`, so boot firmware reboots instead of entering
  crash dump mode, and `kernel.panic` to `--panic-timeout`, so the panic
  resets the target; a write the firmware did not take is a FAIL;
- writes a unique marker to the kernel log, records the boot ID, uptime,
  command line and pstore records;
- reports PASS and then, `--delay` seconds later, triggers a panic with
  `echo c > /proc/sysrq-trigger` from a detached process, so the result is
  published before the target goes down.

`--phase verify`, in the next boot:

- requires a new boot ID;
- requires `download_mode` to be back at the kernel command line default;
- requires a pstore record (in `/sys/fs/pstore`, or archived by
  systemd-pstore in `/var/lib/systemd/pstore`) holding the marker and the
  panic message; without a registered pstore backend (no `efi_pstore` or
  ramoops) this check is a SKIP;
- logs the previous boot's kernel journal when it is persistent.

When arm does not trigger the panic (SKIP or FAIL), `--fallback-reboot 1`
reboots the target anyway, so a job that waits for the next boot proceeds;
verify then reports SKIP with the arm reason. Arm restores `download_mode`
and `kernel.panic` itself when it does not panic.

## Usage

```sh
./run.sh --phase arm
# wait for the target to boot again, then from the same directory:
./run.sh --phase verify
```

| Option | Default | Meaning |
|---|---|---|
| `--phase` | `arm` | `arm` or `verify` |
| `--state-dir` | `./results/Panic_Warm_Reset_Pstore_Validation/state` | State shared by both phases |
| `--delay` | `15` | Seconds between the arm result and the panic |
| `--panic-timeout` | `5` | `kernel.panic` seconds before the reset |
| `--fallback-reboot` | `1` | `1` reboots when arm does not panic |

The YAML declares `testkit: reboot: mode: warm`, which makes the LAVA CI run
the arm phase, wait for the target to boot again without a power reset and run
the verify phase with the same `STATE_DIR`.

Evidence is written to `./results/Panic_Warm_Reset_Pstore_Validation/run-*`
and the result to `./Panic_Warm_Reset_Pstore_Validation.res`.
