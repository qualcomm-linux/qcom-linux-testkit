Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# PMIC_Model_Validation

Checks the PMIC information that the kernel's socinfo driver reports in debugfs:
`/sys/kernel/debug/qcom_socinfo/pmic_model`, `pmic_model_array` and `pmic_die_rev`.

## Coverage

The test does not need a list of expected PMICs. It checks that the three files are
readable, well-formed and consistent with each other:

- `pmic_model` is one known model name (letters, digits, `_`, `+`, `-`).
- `pmic_model_array` has at least one line, and its first entry is a known
  `<model> <major>.<minor>` entry.
- every other line of `pmic_model_array` is a `<model> <major>.<minor>` entry, or an
  entry that the kernel has no name for, which is only counted.
- `pmic_model` equals the model of the first entry of `pmic_model_array`.
- `pmic_die_rev` is a `<major>.<minor>` revision and equals, exactly, the revision of
  that first entry.

The primary PMIC must be known. If `pmic_model` or the first entry of
`pmic_model_array` is a model number that the kernel has no name for, the test fails.

An optional reference check can be turned on from the job: when
`PMIC_ALLOWED_MODELS` is set, `pmic_model` must be one of its entries. The list is
supplied by the job configuration and is not kept in this repository.

The test does not verify that the PMIC list is the right one for a board or that the
PMICs work. It checks the data that the firmware and the kernel report.

## Parameters

| Name | Default | Meaning |
|---|---|---|
| `PMIC_ALLOWED_MODELS` | empty | Space or comma separated model names. When set, `pmic_model` must be in the list, otherwise the test FAILs. Empty skips this check. |
| `SHOW_PMIC_IDENTIFIERS` | `0` | `1` prints the model names and revisions. With `0`, the logs and the messages contain counts only, so no PMIC identifier is exposed. |

## Prerequisites

- Root access, because debugfs is readable by root only.
- debugfs mounted at `/sys/kernel/debug` (or `/debug`) with the `qcom_socinfo`
  directory, which needs `CONFIG_DEBUG_FS` and the socinfo driver. The test does not
  mount debugfs. debugfs is optional on production images, so the test skips when it
  is not available.
- A socinfo version that exposes `pmic_model`. `pmic_model_array` and
  `pmic_die_rev` are checked when present.
- Base utilities: `cat`, `tr`, `grep` (the debugfs helper uses `grep`). A missing
  utility is recovered through the shared package provider where the image allows
  it, and the test skips when it cannot be found. `TESTKIT_IMAGE_ONLY=1` turns the
  recovery off.

The test only reads files. It changes no module, service, mount or setting, so
there is nothing to clean up on the device.

## Usage

```sh
cd Runner
./run-test.sh PMIC_Model_Validation
```

It can also be run directly, with the optional parameters as environment variables:

```sh
cd Runner/suites/Kernel/Baseport/PMIC_Model_Validation
./run.sh
SHOW_PMIC_IDENTIFIERS=1 ./run.sh
```

## Results and logs

All files are written to the directory the test is started from. That is the suite
directory when the test runs through `run-test.sh`, the LAVA definition, or
`./run.sh` inside the suite directory:

| File | Content |
|---|---|
| `PMIC_Model_Validation.res` | Final verdict: `PASS`, `FAIL` or `SKIP` |
| `PMIC_Model_Validation_stdout_<time>.log` | Captured console output of the run |

By default the console shows the number of PMIC entries, how many are unknown to the
kernel and how many are malformed, and the verdict. With `SHOW_PMIC_IDENTIFIERS=1`
it also shows the model, the die revision and every `pmic_model_array` line.

These files are runtime output and must not be committed.

## PASS, FAIL and SKIP

| Verdict | Condition |
|---|---|
| PASS | `pmic_model` is well-formed, every `pmic_model_array` line is well-formed, `pmic_model` equals the model of the first array entry, `pmic_die_rev` is well-formed and equals the revision of that first entry, and `pmic_model` is in `PMIC_ALLOWED_MODELS` when that is set. |
| FAIL | `pmic_model`, `pmic_model_array` or `pmic_die_rev` exists but cannot be read, or is malformed or empty. |
| FAIL | `pmic_model` or the first entry of `pmic_model_array` is unknown to the kernel (the primary PMIC has no model name). |
| FAIL | `pmic_model` differs from the model of the first entry of `pmic_model_array`. |
| FAIL | `pmic_die_rev` differs from the revision of the first entry of `pmic_model_array`. |
| FAIL | `PMIC_ALLOWED_MODELS` is set and `pmic_model` is not in it, or the list has an entry that is not a model name. |
| FAIL | `SHOW_PMIC_IDENTIFIERS` is not `0` or `1`. |
| SKIP | debugfs is not mounted or not readable. |
| SKIP | `<debugfs>/qcom_socinfo` or `pmic_model` is not available. |
| SKIP | A required base utility is missing. |

## LAVA publication

The LAVA definition publishes the result with
`send-to-lava.sh PMIC_Model_Validation.res --strict --expected-testcase-id PMIC_Model_Validation`.
If `run.sh` exits early and leaves no valid result, the publish step fails instead
of reporting nothing. The step is the last one in the definition, so its failure
status is kept.

## Shared helper

The suite uses `socinfra_debugfs_root` from `Runner/utils/functestlib.sh`, which
prints the mounted debugfs root.
