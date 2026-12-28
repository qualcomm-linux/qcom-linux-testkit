Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# DCC Trigger Latency KPI

Measures how long a Qualcomm Data Capture and Compare (DCC) software trigger
takes and how long it takes to read the captured data back.

The test programs and enables one free link list with a safe read (one word
of the GCC GPLL0 mode register by default), with the kernel default lists
disabled as in DCC-Software-Trigger-Capture. After `--warmup` unmeasured
triggers it measures `--samples` times:

| Metric | Interval |
|---|---|
| `trigger` | Writing `1` to `trigger` until the write returns. The driver returns once the DCC engine is idle again, so this is the capture time. |
| `readback` | Reading the whole `/dev/dcc_sram` after the trigger. |
| `total` | Trigger-to-readback: the trigger write until the SRAM data is read. |
| `clock-overhead` | Two back-to-back clock readings, the floor included in every sample. |

Each metric is reported in microseconds as samples, median, minimum and
maximum in the log and in `kpi.tsv`, with the kernel, SRAM size, list
instruction and clock source as provenance. A sample whose wall-clock
interval disagrees with `/proc/uptime` (a clock step) is discarded. The
measured triggers must replace SRAM poison words, so the timing is of a real
capture. The goals are optional and compare the median.

## Prerequisites

- A debug build (`CONFIG_QCOM_DCC`, `CONFIG_QCOM_DCC_DEV` from
  `qcom_debug.config`, meta-qcom `DEBUG_BUILD=1`). Other images SKIP.
- Root, debugfs, a SoC listed by `qcom-dcc-dev` and a free link list.

## Usage

```sh
cd Runner/suites/Kernel/DEBUG/DCC-Trigger-Latency-KPI
./run.sh
./run.sh --samples 100 --max-trigger-us 5000
```

| Option | Default | Meaning |
|---|---|---|
| `--samples N` | 30 | Measured triggers |
| `--warmup N` | 3 | Unmeasured triggers first |
| `--list auto\|N` | auto | Link list to use |
| `--address 0xADDR`, `--words N` | GCC GPLL0 mode register, 1 | Register to capture |
| `--max-trigger-us N` | none | Goal for the median trigger time |
| `--max-readback-us N` | none | Goal for the median trigger-to-readback time |
