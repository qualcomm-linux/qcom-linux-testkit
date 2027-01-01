Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# ETR_Byte_Counter_Interrupt_Validation

Debug build validation of the CTCU byte counter of a TMC-ETR: the CTCU interrupt count in /proc/interrupts must grow by the bytes streamed through /dev/tmc_etrN divided by the programmed block size (buffer_size / 20), for each ETR buffer size. Needs the posted byte-cntr series (FROMLIST); SKIP when irq_enabled or the CTCU interrupt is absent. Debug build only.

## What is validated

- For every buffer size: enable irq_enabled, the ETR sink and the CPU trace source, start a busy workload on the source CPU, stream the trace through the byte-cntr read of `/dev/tmc_etrN`, stop the trace and read the last buffer with the generic read.
- The CTCU interrupt delta in `/proc/interrupts` must equal `bytes / (buffer_size / 20)` within `--tolerance-pct` or `--abs-tolerance` interrupts, whichever is larger. A missing or wrong count FAILs. A count above the range is never accepted. When the session lost trace (a `Data overwrite happened` warning or a last buffer that came back full) and the loss could explain the extra interrupts, the session is repeated up to two more times and the count is judged on a session without loss; when every session lost trace the size FAILs naming the loss. An interrupt storm or a wrong threshold FAILs directly; the overwrite itself also FAILs in ETR_Byte_Counter_Stream_Integrity.
- When fewer than two blocks were streamed after `--duration`, the trace keeps running (polled each second) up to four times the duration. A size that still has fewer than two blocks FAILs naming the bytes traced, the same verdict as in the other byte-counter suites.

## Standalone usage

```sh
cd Runner/suites/Kernel/DEBUG/ETR_Byte_Counter_Interrupt_Validation
./run.sh [options]
cat ETR_Byte_Counter_Interrupt_Validation.res
```

The runner needs root, python3 and the debug build. It prints every step, the sampled values and the verdict evidence to stdout and does not need LAVA, the controller or a network. Parameters (YAML param = option, same defaults):

- `BUFFER_SIZES` = `--buffer-sizes` (default "0x100000 0x1000000"): ETR buffer sizes in bytes, space separated; the block size is buffer_size / 20
- `DURATION` = `--duration` (default "8"): traced seconds per buffer size
- `TOLERANCE_PCT` = `--tolerance-pct` (default "30"): accepted deviation of the interrupt count, percent
- `ABS_TOLERANCE` = `--abs-tolerance` (default "2"): accepted deviation in interrupts when larger than the percentage
- `ETR` = `--etr` (default none): ETR device name, default the first ETR wired to the CTCU

## Interface and expected SKIP

The suite follows the posted series "coresight: ctcu: Enable byte-cntr function for TMC ETR" (v27, FROMLIST): `/sys/bus/coresight/devices/ctcuN/irq_enabled<port>`, the byte-cntr read of `/dev/tmc_etrN` and one CTCU interrupt per port in `/proc/interrupts`. With irq_enabled=1 and an ETR buffer of at least 1 MiB the driver programs one interrupt per `buffer_size / 20` bytes (`ctcu_byte_cntr_start()`).

SKIP with the exact missing item when: no CTCU or no `irq_enabled<port>` attribute exists (the kernel lacks the series, qualcomm-linux/kernel `qcom-next` `coresight-ctcu-core.c` does not carry it yet), the CTCU has no interrupt line in `/proc/interrupts` (device tree without the `interrupts` property), no ETR is wired to the CTCU, no schedulable CPU trace source reaches the ETR, or trace is already active. A present but misbehaving byte counter FAILs.

## Image matrix

| Image | Result |
|---|---|
| debug (Config 1 plus debug.config and qcom_debug.config) | runs; CoreSight, CTCU and TMC are built from the kernel recipe selected by meta-qcom (linux-qcom-next, branch qcom-next) |
| base and overlay (Config 2) | not dispatched, CoreSight debug is validated on the debug build only; a run there SKIPs on the missing runtime nodes |

Build requirement: debug. The ETR buffer mode is set to `tmc-sg` when offered, the reserved and CATU modes start no byte counter (`ctcu_byte_cntr_start()`). Every attribute and the cpuidle states changed are restored on every exit; a failed restore is FAIL.
