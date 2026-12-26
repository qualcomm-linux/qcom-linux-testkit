Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# qrtr_lookup_validation

Verifies that QRTR (Qualcomm IPC Router) services are registered on the target,
using the `qrtr-lookup` command. The test can check that any "Test service" is
registered, or that a named subsystem (ADSP, CDSP, WPSS, modem and others) is
registered with its expected QRTR instance ID.

## Prerequisites

- Root access.
- The `qrtr-lookup` program in `PATH`.
- Base utilities: `grep`, `awk`, `tr`.
- The helper functions of `Runner/utils/functestlib.sh` (see "Shared helpers").
- The subsystem to check must be running and registered with QRTR.

The test never installs packages. When `qrtr-lookup` is missing it skips.

## Usage

```sh
cd Runner
./run-test.sh qrtr_lookup_validation
./run-test.sh qrtr_lookup_validation -t cdsp
```

It can also be run directly:

```sh
cd Runner/suites/Kernel/Baseport/IPC/qrtr_lookup_validation
./run.sh              # passes when any "Test service" is registered
./run.sh -t audio     # checks the ADSP audio PD (ID 33)
./run.sh -t cdsp      # checks the CDSP (ID 64)
./run.sh -t wpss      # checks the WPSS (ID 128)
./run.sh -i 99        # checks the instance ID 99
./run.sh -h           # show the help
```

| Option | Meaning | Default |
|---|---|---|
| `-t <name>` | Subsystem name, case insensitive. It is mapped to its instance ID and replaces any `-i` value. | none |
| `-i <id>` | QRTR instance ID, a number. Use it for IDs that have no name below. | none |
| `-h` | Show the help | |

### Supported target names

| Subsystem | Target names | Instance ID |
|---|---|---|
| ADSP | `adsp`, `adsp-root` | 32 |
| ADSP audio PD | `audio`, `adsp-audiopd` | 33 |
| ADSP sensor PD | `sensor`, `adsp-sensorpd` | 34 |
| ADSP charger PD | `charger`, `adsp-chargerpd` | 35 |
| CDSP | `cdsp` | 64 |
| CDSP 1 | `cdsp1` | 72 |
| GPDSP 0 | `gpdsp0`, `gpdsp0-root` | 112 |
| GPDSP 0 user PD | `gpdsp0-user` | 113 |
| GPDSP 1 | `gpdsp1`, `gpdsp1-root` | 120 |
| GPDSP 1 user PD | `gpdsp1-user` | 121 |
| WPSS | `wpss` | 128 |
| SOC CP | `soccp` | 141 |
| DCP | `dcp` | 142 |
| Modem | `mpss`, `modem` | 5 |
| Modem OEM PD | `mpss-oempd`, `modem-oempd` | 6 |

## How it works

- **With `-t` or `-i`:** the test looks for a `qrtr-lookup` line whose third
  column (the instance) equals the ID.
- **Without options:** the test lists every `qrtr-lookup` line that contains
  "Test service", prints the instance IDs (3rd column) with their names, and
  passes when at least one exists. The test servers run on the remote processors
  (ADSP, CDSP, GPDSP and others) and come up when each subsystem boots, so finding
  one shows that QRTR works for that subsystem. Use `-t` to require one particular
  subsystem.
- With `-t` or `-i`, the header line of the `qrtr-lookup` output is skipped, and only
  numeric instance IDs are considered.
- After a pass, it saves a kernel log scan for `qrtr` and `qmi` messages. The scan
  is informational and does not change the verdict.

## Shared helpers

The test uses these helpers from `Runner/utils/functestlib.sh`, grouped with the
existing QRTR helpers (`qrtr_runtime_present`, `qrtr_capture_topology` and
`qrtr_topology_has_service`):

| Helper | Purpose |
|---|---|
| `qrtr_id_exists <id>` | Succeeds when a service with this instance ID is listed |
| `get_qrtr_id_from_name <name>` | Maps a subsystem name to its instance ID |
| `get_qrtr_name_from_id <id>` | Maps an instance ID to a display name |

## Results and logs

All files are written to the directory the test is started from. That is the suite
directory when the test runs through `run-test.sh`, the LAVA definition, or
`./run.sh` inside the suite directory:

| File | Content |
|---|---|
| `qrtr_lookup_validation.res` | Final verdict: `qrtr_lookup_validation PASS`, `FAIL` or `SKIP` |
| `qrtr_lookup_validation_stdout_<time>.log` | Captured console output of the run |
| `dmesg_snapshot.log`, `dmesg_errors.log` | Kernel log scan, written after a pass |

These files are runtime output and must not be committed.

## PASS, FAIL and SKIP

| Verdict | Condition |
|---|---|
| PASS | The requested instance ID is registered, or, without options, at least one "Test service" is registered. |
| FAIL | The requested instance ID is not in the `qrtr-lookup` output. |
| FAIL | Without options, no "Test service" line is found. |
| FAIL | The suite directory cannot be found. |
| FAIL | The `-t` name is unknown, the `-i` value is not a number, or an option is invalid or missing a value. |
| SKIP | `qrtr-lookup` or another base utility is missing. |

## LAVA

The YAML runs `./run.sh -t "$REMOTE_PROC"`, with `REMOTE_PROC` set to `adsp` by
default. To check more subsystems, run the suite once for each target name.

## Cleanup

The test changes no module, service, mount or setting, so there is nothing to
restore on the device.
