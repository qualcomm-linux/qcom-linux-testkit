Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# SoC_Infra_Chip_Family_Validation

Checks that the chip family that the kernel's socinfo driver reports in debugfs
(`/sys/kernel/debug/qcom_socinfo/chip_family`) is well-formed and equals the chip
family that the job says the platform should report.

## Coverage

The runner is generic. It contains no list of chips, families or identifiers.

1. It reads `chip_family`, which is printed as a hexadecimal value such as
   `0x00000091`, and checks that it is one `0x` value of at most eight hexadecimal
   digits.
2. It reads the expected chip family from the `EXPECTED_CHIP_FAMILY` parameter. The
   value is supplied by the job, as a decimal number (`145`) or a `0x` hexadecimal
   number (`0x91`).
3. It converts both to decimal and compares them.

The expected value comes from outside the runner on purpose. The suite therefore
does not need a change for a new SoC, and it never derives the expected value from
the firmware data that it is checking.

It does not verify the identity of the silicon beyond this comparison, and it
cannot judge a platform for which no expected value is supplied.

## Parameters

| Name | Default | Meaning |
|---|---|---|
| `EXPECTED_CHIP_FAMILY` | empty | The expected chip family ID, decimal or `0x` hexadecimal. Empty means no reference was supplied and the test skips. |
| `SHOW_CHIP_IDENTIFIERS` | `0` | `1` prints the reported and the expected values. With `0`, the logs and the messages never contain a chip identifier. |

How a job supplies `EXPECTED_CHIP_FAMILY` for each platform is decided outside this
repository, so that internal data is not published here.

## Prerequisites

- Root access, because debugfs is readable by root only.
- debugfs mounted at `/sys/kernel/debug` (or `/debug`) with the `qcom_socinfo`
  directory, which needs `CONFIG_DEBUG_FS` and the socinfo driver. The test does not
  mount debugfs. debugfs is optional on production images, so the test skips when it
  is not available.
- A socinfo version that exposes `chip_family`. Older versions do not, and the test
  skips.
- Base utilities: `cat`, `tr`, `grep` (the debugfs helper uses `grep`). A missing
  utility is recovered through the shared package provider where the image allows
  it, and the test skips when it cannot be found. `TESTKIT_IMAGE_ONLY=1` turns the
  recovery off.

The test only reads files. It changes no module, service, mount or setting, so
there is nothing to clean up on the device.

## Usage

```sh
cd Runner
./run-test.sh SoC_Infra_Chip_Family_Validation
```

It can also be run directly, with the parameters as environment variables:

```sh
cd Runner/suites/Kernel/Baseport/SoC_Infra_Chip_Family_Validation
EXPECTED_CHIP_FAMILY=<value> ./run.sh
```

## Results and logs

All files are written to the directory the test is started from. That is the suite
directory when the test runs through `run-test.sh`, the LAVA definition, or
`./run.sh` inside the suite directory:

| File | Content |
|---|---|
| `SoC_Infra_Chip_Family_Validation.res` | Final verdict: `PASS`, `FAIL` or `SKIP` |
| `SoC_Infra_Chip_Family_Validation_stdout_<time>.log` | Captured console output of the run |

By default the console shows the verdict and no identifiers. With
`SHOW_CHIP_IDENTIFIERS=1` it also shows the reported value and the expected value.

These files are runtime output and must not be committed.

## PASS, FAIL and SKIP

| Verdict | Condition |
|---|---|
| PASS | `chip_family` is a valid `0x` value and equals `EXPECTED_CHIP_FAMILY`. |
| FAIL | `chip_family` exists but cannot be read, or is not a single `0x` hexadecimal value of at most eight digits. This applies whether or not a reference is supplied. |
| FAIL | `chip_family` differs from `EXPECTED_CHIP_FAMILY`. |
| FAIL | `EXPECTED_CHIP_FAMILY` is set but is not a decimal or `0x` hexadecimal number. |
| FAIL | `SHOW_CHIP_IDENTIFIERS` is not `0` or `1`. |
| SKIP | `EXPECTED_CHIP_FAMILY` is empty, so there is nothing to compare with. |
| SKIP | debugfs is not mounted or not readable. |
| SKIP | `<debugfs>/qcom_socinfo` or `chip_family` is not available. |
| SKIP | A required base utility is missing. |

## LAVA publication

The LAVA definition publishes the result with
`send-to-lava.sh SoC_Infra_Chip_Family_Validation.res --strict --expected-testcase-id SoC_Infra_Chip_Family_Validation`.
If `run.sh` exits early and leaves no valid result, the publish step fails instead
of reporting nothing. The step is the last one in the definition, so its failure
status is kept.

## Shared helper

The suite uses `socinfra_debugfs_root` from `Runner/utils/functestlib.sh`, which
prints the mounted debugfs root.
