Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# qcci_test

Validates the QMI framework with the `qcci_test` utility. The test runs one of
three test types against a QMI "Test service" instance found with `qrtr-lookup`:

| Type | Test |
|---|---|
| 1 | Basic (default) |
| 2 | Data |
| 3 | Indication |

By default it runs the Basic test on the first detected service (index 0).

## Prerequisites

- Root access.
- The `qcci_test` program and the `qrtr-lookup` program in `PATH`.
- At least one registered QMI "Test service" visible in the `qrtr-lookup` output.
- Base utility: `grep`.

The test never installs packages. When a program is missing it skips.

## How it works

1. Counts the services in `qrtr-lookup | grep -c "Test service"`.
2. Checks that the requested service index exists (the index starts at 0).
3. Runs `qcci_test -t <test_type> -s <service_index>`.
4. After a successful run, saves a kernel log scan for `qcci`, `qmi` and `qrtr`
   messages. The scan is informational and does not change the verdict.

## Usage

```sh
cd Runner
./run-test.sh qcci_test
./run-test.sh qcci_test -t 2 -s 1
```

It can also be run directly:

```sh
cd Runner/suites/Kernel/Baseport/IPC/qcci_test
./run.sh            # Basic test on service index 0
./run.sh -t 2       # Data test on service index 0
./run.sh -t 3       # Indication test on service index 0
./run.sh -s 1       # Basic test on service index 1
./run.sh -t 2 -s 1  # Data test on service index 1
./run.sh -h         # Show the help
```

| Option | Meaning | Default |
|---|---|---|
| `-t <type>` | Test type, a number | `1` |
| `-s <index>` | Service index, a number starting at 0 | `0` |
| `-h` | Show the help | |

## Results and logs

All files are written to the directory the test is started from. That is the suite
directory when the test runs through `run-test.sh`, the LAVA definition, or
`./run.sh` inside the suite directory:

| File | Content |
|---|---|
| `qcci_test.res` | Final verdict: `qcci_test PASS`, `FAIL` or `SKIP` |
| `qcci_test_stdout_<time>.log` | Captured console output of the run |
| `dmesg_snapshot.log`, `dmesg_errors.log` | Kernel log scan, written after a successful run |

These files are runtime output and must not be committed.

## PASS, FAIL and SKIP

| Verdict | Condition |
|---|---|
| PASS | `qcci_test` exits successfully for the chosen type and service index. |
| FAIL | `qcci_test` exits with an error. |
| FAIL | The requested service index is not below the number of services found. |
| FAIL | An option is invalid or missing a value, or a value is not a number. |
| FAIL | The suite directory cannot be found. |
| SKIP | `qcci_test` or `qrtr-lookup` is missing. |
| SKIP | `qrtr-lookup` shows no QMI "Test service". |

## Cleanup

The test changes no module, service, mount or setting, so there is nothing to
restore on the device.
