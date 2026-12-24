Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# SoCinfo_ABI_Validation

Validates the Qualcomm socinfo driver interface (`drivers/soc/qcom/socinfo.c`).

The test applies when the runtime device tree has an enabled `qcom,smem` node.
It then requires:

- the `qcom-socinfo` platform device registered by the smem driver to be bound
  to the socinfo driver (a modular `socinfo` driver is loaded if needed and
  unloaded afterwards);
- a soc device under `/sys/bus/soc/devices` with family `Snapdragon`, whose
  `soc_id` is a nonzero decimal value, `revision` is `major.minor`, `machine`
  is printable and `serial_number`, when present, is a 32-bit decimal value;
- every attribute to read the same value twice;
- when the device tree root has `qcom,msm-id` and `--require-dt-msm-id 1` is
  given, the running `soc_id` to be one of its cells (otherwise a mismatch is
  only logged as a warning);
- when debugfs is mounted, every `qcom_socinfo` entry that the reported
  `info_fmt` defines (formats 0.1 to 0.23) to exist, with the numeric entries
  in the driver's `0x%08x` or decimal format, and `serial_number` to exist for
  format 0.10 and later;
- no socinfo errors and no faults with socinfo frames in the kernel log,
  including `Couldn't find socinfo` from the probe. An empty or unreadable
  kernel log is a SKIP for this check.

A `machine` equal to the device-tree model means the running `soc_id` is not
in the kernel's socinfo table, and the kernel falls back to the model string.
The result then names the fallback and a warning is logged.
`--require-socinfo-name 1` makes it a FAIL.

Debugfs is optional. Without it, the format check is recorded as SKIP and the
sysfs checks still decide the result. A newer socinfo format that the driver
does not handle is also a SKIP for the format check.

Yocto images use the image-provided tools, and no packages are installed on
any distribution.

## Usage

```sh
./run.sh
./run.sh --expect-soc-id 555 --expect-revision 2.0
./run.sh --expect-machine QCS6490
./run.sh --require-socinfo-name 1
```

| Option | Default | Meaning |
|---|---|---|
| `--expect-soc-id` | unset | Require this decimal `soc_id` |
| `--expect-machine` | unset | Require this `machine` name |
| `--expect-revision` | unset | Require this `major.minor` revision |
| `--require-dt-msm-id` | `0` | `1` fails when `qcom,msm-id` in the device tree does not list the running `soc_id` |
| `--require-socinfo-name` | `0` | `1` fails when `machine` is the device-tree model fallback instead of a socinfo table name |

The Yocto YAML exposes `EXPECT_SOC_ID`, `EXPECT_MACHINE`, `EXPECT_REVISION`,
`REQUIRE_DT_MSM_ID` and `REQUIRE_SOCINFO_NAME`, all `null` by default so only
discovered values are checked.

Evidence is written to `./results/SoCinfo_ABI_Validation/run-*` and the result
to `./SoCinfo_ABI_Validation.res`.
