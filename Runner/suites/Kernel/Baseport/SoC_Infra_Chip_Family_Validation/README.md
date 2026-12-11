Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# SoC_Infra_Chip_Family_Validation

Checks that the chip family the kernel's socinfo driver reports in debugfs
(`/sys/kernel/debug/qcom_socinfo/chip_family`) is the family expected for the part
named by `/sys/kernel/debug/qcom_socinfo/chip_id`.

## Coverage

The test reads `chip_family`, which is printed as a hexadecimal value such as
`0x00000076`, and checks that it is one `0x` value of at most eight hexadecimal
digits. It converts the value to decimal. It then reads `chip_id`, a chip name such
as `QCS6490`, looks up the family of that chip name in a table, and compares the
decimal value with the chip family ID of that family.

- A `chip_id` that is in the table and a `chip_family` that differs from the ID of
  its family FAIL.
- A `chip_id` that is not in the table SKIPs. The log shows the value read, so the
  chip can be added.
- A `chip_family` that cannot be read, is empty, or is not a single `0x` value
  FAILs whether or not the chip is in the table.

`chip_id` and `chip_family` come from the same socinfo data, so the test checks
that the two are consistent with the table. It does not prove the identity of the
silicon independently, and it only knows the chips that are listed.

## Prerequisites

- Root access, because debugfs is readable by root only.
- debugfs mounted at `/sys/kernel/debug` (or `/debug`) with the `qcom_socinfo`
  directory, which needs `CONFIG_DEBUG_FS` and the socinfo driver. The test does
  not mount debugfs. debugfs is optional on production images, so the test skips
  when it is not available.
- A socinfo version that exposes `chip_family` and `chip_id`. Older versions do not,
  and the test skips.
- Base utilities: `cat`, `tr`. The test never installs packages. It skips when a
  utility is missing.

The test only reads files. It changes no module, service, mount or setting, so
there is nothing to clean up on the device.

## Data

The expected values live in two tables at the top of `run.sh`:

- `CHIP_FAMILIES` lists `<family> <decimal ID>` rows. The IDs come from IPCAT.
- `CHIP_IDS` lists `<chip_id> <family>` rows. `<chip_id>` is the value of
  `qcom_socinfo/chip_id` in upper case, matched as a shell pattern, so `?` stands
  for one character (for example `X1P4?100` matches both `X1P4x100` and
  `X1P42100`). Lines starting with `#` are comments. Several chip names can map to
  one family, including the platform-style names some parts report, such as
  `QCS_LEMANS`.

### New devices

New devices are not covered automatically. A device whose `chip_id` is not in
`CHIP_IDS` gets a SKIP, and the log prints the `chip_id` and `chip_family` it
reported. When a new device or SoC is added, its `chip_id` and `chip_family`
details must be added to the tables in the same change that brings the device up,
so the test starts checking it instead of skipping. Read them from the device:

```sh
cat /sys/kernel/debug/qcom_socinfo/chip_id
cat /sys/kernel/debug/qcom_socinfo/chip_family
```

then add a `CHIP_IDS` row for the `chip_id`, and a `CHIP_FAMILIES` row when the
family is new. The decimal ID is the `chip_family` value converted from
hexadecimal, for example `0x00000076` is 118. Confirm both values against IPCAT
before adding them.

## Usage

The suite has no command-line options and no environment overrides.

```sh
cd Runner
./run-test.sh SoC_Infra_Chip_Family_Validation
```

It can also be run directly:

```sh
cd Runner/suites/Kernel/Baseport/SoC_Infra_Chip_Family_Validation
./run.sh
```

## Results and logs

All files are written to the directory the test is started from. That is the suite
directory when the test runs through `run-test.sh`, the LAVA definition, or
`./run.sh` inside the suite directory:

| File | Content |
|---|---|
| `SoC_Infra_Chip_Family_Validation.res` | Final verdict: `PASS`, `FAIL` or `SKIP` |
| `SoC_Infra_Chip_Family_Validation_stdout_<time>.log` | Captured console output of the run |

The console output shows the value read, the chip and the expected family:

```
chip_family=0x00000076 (118) family=Kodiak
SoC machine=QCS6490 soc_id=...
chip_id=QCS6490
Expected for chip_id QCS6490: family=Kodiak id=118
```

These files are runtime output and must not be committed.

## PASS, FAIL and SKIP

| Verdict | Condition |
|---|---|
| PASS | `chip_family` is a valid `0x` value, `chip_id` is in the table, and the value equals the ID of the family of that chip. |
| FAIL | `chip_family` exists but cannot be read, is empty, or is not a single `0x` hexadecimal value of at most eight digits. |
| FAIL | `chip_id` exists but cannot be read. |
| FAIL | `chip_id` is in the table and `chip_family` differs from the ID of its family. |
| FAIL | The table is inconsistent: the family of a chip has no valid ID in `CHIP_FAMILIES`. |
| SKIP | debugfs is not mounted or not readable. |
| SKIP | `<debugfs>/qcom_socinfo` or `chip_family` is not available. |
| SKIP | `chip_id` is not exposed or is empty, so the expected family is unknown. |
| SKIP | `chip_id` is not in `CHIP_IDS`. |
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
