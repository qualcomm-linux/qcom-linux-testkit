Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# SoCinfo_Serial_ChipID_Validation

Validates reading the SoC serial number and chip id through the Qualcomm
socinfo driver (`drivers/soc/qcom/socinfo.c`):

- `serial_number` of the Snapdragon soc device under `/sys/bus/soc/devices`,
  which the driver exports when the SMEM socinfo format is 0.10 or later;
- `chip_id` under debugfs `qcom_socinfo`, exported for format 0.13 and later.

The test applies when the runtime device tree has an enabled `qcom,smem` node
and requires the socinfo driver to be bound, as in
[SoCinfo_ABI_Validation](../SoCinfo_ABI_Validation/README.md).

For each value it requires:

- presence for the reported socinfo format; if debugfs is not mounted, the
  format is unknown and a missing value is a SKIP;
- a well-formed value: `serial_number` is a 32-bit decimal value and is
  nonzero unless `--allow-zero-serial 1`; `chip_id` is printable and at most
  31 characters. A `chip_id` entry that exists but is empty, because the
  firmware left the SMEM field blank, is a SKIP unless `--expect-chip-id` is
  given;
- the same `soc_id|serial_number|chip_id` sample in `--reads` sequential
  reads and in `--readers` concurrent readers, each doing `--reads` reads.
  This runs even when neither `serial_number` nor `chip_id` is available, to
  check `soc_id` stability;
- with `--exercise 1`, the same identity after unbinding and rebinding the
  socinfo driver. The soc device must disappear on unbind and come back on
  bind. The driver is always rebound on exit.

`--expect-serial` and `--expect-chip-id` compare the values with the identity
recorded for the board.

The values come from SMEM, which the boot firmware fills from the fuses. The
test cannot tell whether a nonzero value matches the physical fuse without an
expected value.

## Usage

```sh
./run.sh
./run.sh --readers 8 --reads 50
./run.sh --exercise 1
./run.sh --expect-serial 1234567890 --expect-chip-id QCS_HAMOA
```

| Option | Default | Meaning |
|---|---|---|
| `--reads` | `20` | Sequential reads, and reads per concurrent reader (1 to 1000) |
| `--readers` | `4` | Concurrent reader processes (1 to 32) |
| `--exercise` | `0` | `1` also unbinds and rebinds the socinfo driver |
| `--allow-zero-serial` | `0` | `1` accepts serial number 0 on unfused parts |
| `--expect-serial` | unset | Require this decimal serial number |
| `--expect-chip-id` | unset | Require this chip id |

The Yocto YAML exposes `READS`, `READERS`, `EXERCISE`, `ALLOW_ZERO_SERIAL`,
`EXPECT_SERIAL` and `EXPECT_CHIP_ID`. The `EXPECT_*` parameters are `null` by
default.

Root is required for debugfs and for `--exercise 1`. Evidence is written to
`./results/SoCinfo_Serial_ChipID_Validation/run-*` and the result to
`./SoCinfo_Serial_ChipID_Validation.res`.
