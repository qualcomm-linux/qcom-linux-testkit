Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# ETR_Byte_Counter_Interrupt_Stability

Debug build stability of the CTCU byte counter of a TMC-ETR: bounded repetition of trace sessions with the byte-cntr reader streaming; every iteration must stream data, raise CTCU interrupts matching the bytes read and leave the CTCU interrupt line present, with file descriptor, MemAvailable and slab figures reported and no CoreSight kernel fault. Needs the posted byte-cntr series (FROMLIST). Debug build only.

## What is validated

- `--iterations` trace sessions, each with the byte-cntr reader streaming for `--duration` seconds.
- Every iteration must stream data, raise CTCU interrupts matching the bytes read, keep the CTCU device and interrupt line, and leave the shell with its starting file descriptor count. The first failing iteration is reported. An iteration that traces fewer than two blocks, even with the window extended to four times the duration, FAILs.
- MemAvailable and SUnreclaim are reported for the run; a SUnreclaim goal is optional (`--max-slab-growth-kb`) and not set by default because no baseline exists yet.

## Standalone usage

```sh
cd Runner/suites/Kernel/DEBUG/ETR_Byte_Counter_Interrupt_Stability
./run.sh [options]
cat ETR_Byte_Counter_Interrupt_Stability.res
```

The runner needs root, python3 and the debug build. It prints every step, the sampled values and the verdict evidence to stdout and does not need LAVA, the controller or a network. Parameters (YAML param = option, same defaults):

- `ITERATIONS` = `--iterations` (default "5"): trace sessions
- `DURATION` = `--duration` (default "5"): traced seconds per iteration
- `BUFFER_SIZE` = `--buffer-size` (default "0x1000000"): ETR buffer size in bytes
- `MAX_SLAB_KB` = `--max-slab-growth-kb` (default "0"): optional SUnreclaim growth goal in kB, 0 only reports
- `TOLERANCE_PCT` = `--tolerance-pct` (default "30"): accepted interrupt-count deviation, percent
- `ABS_TOLERANCE` = `--abs-tolerance` (default "2"): accepted interrupt-count deviation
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
