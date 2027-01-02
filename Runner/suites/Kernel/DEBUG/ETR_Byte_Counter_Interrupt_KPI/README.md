Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# ETR_Byte_Counter_Interrupt_KPI

Debug build KPI of the CTCU byte counter of a TMC-ETR: CTCU interrupt rate (per second), byte-cntr read throughput (kB/s) and bytes per interrupt for a fixed busy workload on one CPU trace source and a fixed ETR buffer, warm-up samples dropped, each sample verified against the programmed block size, median, minimum and maximum reported with optional goals. Needs the posted byte-cntr series (FROMLIST). Debug build only.

## What is validated

- `--warmup` sessions are dropped, `--samples` sessions are measured. Every sample must pass the interrupt-count check against the programmed block size, otherwise the measurement is invalid (FAIL), including a sample with fewer than two blocks of trace.
- Reported per sample and as median/min/max: CTCU interrupts per second, byte-cntr read throughput in kB/s (bytes the byte-cntr read returned while streaming, over the reader's open-to-end-of-file time), the trace rate in kB/s (all trace including the last buffer, over the traced time) and bytes per interrupt. The table is written to `results/ETR_Byte_Counter_Interrupt_KPI.tsv` and printed to the log.
- Goals `--min-irq-rate` and `--min-throughput-kbps` are optional and unset by default: no baseline exists before the first LAVA runs.

## Standalone usage

```sh
cd Runner/suites/Kernel/DEBUG/ETR_Byte_Counter_Interrupt_KPI
./run.sh [options]
cat ETR_Byte_Counter_Interrupt_KPI.res
```

The runner needs root, python3 and the debug build. It prints every step, the sampled values and the verdict evidence to stdout and does not need LAVA, the controller or a network. Parameters (YAML param = option, same defaults):

- `SAMPLES` = `--samples` (default "5"): measured samples
- `WARMUP` = `--warmup` (default "1"): warm-up samples
- `DURATION` = `--duration` (default "8"): traced seconds per sample
- `BUFFER_SIZE` = `--buffer-size` (default "0x1000000"): ETR buffer size in bytes
- `MIN_IRQ_RATE` = `--min-irq-rate` (default "0"): optional goal, median interrupts/s, 0 none
- `MIN_KBPS` = `--min-throughput-kbps` (default "0"): optional goal, median kB/s, 0 none
- `TOLERANCE_PCT` = `--tolerance-pct` (default "30"): accepted interrupt-count deviation per sample, percent
- `ABS_TOLERANCE` = `--abs-tolerance` (default "2"): accepted interrupt-count deviation per sample
- `ETR` = `--etr` (default none): ETR device name

## Interface and expected SKIP

The suite follows the posted series "coresight: ctcu: Enable byte-cntr function for TMC ETR" (v27, FROMLIST): `/sys/bus/coresight/devices/ctcuN/irq_enabled<port>`, the byte-cntr read of `/dev/tmc_etrN` and one CTCU interrupt per port in `/proc/interrupts`. With irq_enabled=1 and an ETR buffer of at least 1 MiB the driver programs one interrupt per `buffer_size / 20` bytes (`ctcu_byte_cntr_start()`).

SKIP with the exact missing item when: no CTCU or no `irq_enabled<port>` attribute exists (the kernel lacks the series, qualcomm-linux/kernel `qcom-next` `coresight-ctcu-core.c` does not carry it yet), the CTCU has no interrupt line in `/proc/interrupts` (device tree without the `interrupts` property), no ETR is wired to the CTCU, no schedulable CPU trace source reaches the ETR, or trace is already active. A present but misbehaving byte counter FAILs.

## Image matrix

| Image | Result |
|---|---|
| debug (Config 1 plus debug.config and qcom_debug.config) | runs; CoreSight, CTCU and TMC are built from the kernel recipe selected by meta-qcom (linux-qcom-next, branch qcom-next) |
| base and overlay (Config 2) | not dispatched, CoreSight debug is validated on the debug build only; a run there SKIPs on the missing runtime nodes |

Build requirement: debug. The ETR buffer mode is set to `tmc-sg` when offered, the reserved and CATU modes start no byte counter (`ctcu_byte_cntr_start()`). Every attribute and the cpuidle states changed are restored on every exit; a failed restore is FAIL.
