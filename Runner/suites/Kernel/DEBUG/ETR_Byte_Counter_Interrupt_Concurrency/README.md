Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# ETR_Byte_Counter_Interrupt_Concurrency

Debug build validation of the byte-cntr read of a TMC-ETR with overlapping clients: while one reader streams under CPU load on other CPUs, N clients open /dev/tmc_etrN and N writers change irq_enabled simultaneously; every extra open must get EBUSY, every write must be refused, and the streaming reader keeps its data and the CTCU interrupt count matches the bytes read. Needs the posted byte-cntr series (FROMLIST). Debug build only.

## What is validated

- One reader streams from `/dev/tmc_etrN` while `--clients` openers race for the node and `--clients` writers race to clear `irq_enabled<port>`, with `--load-cpus` other CPUs busy.
- Every extra open must return EBUSY, every write must be refused, the streaming reader keeps receiving data, the interrupt count matches the bytes read and the kernel log stays clean.
- When a session loses trace, the interrupt count cannot be judged on it and the session is repeated up to twice; the count is judged on a session without loss (FAIL when all three lost trace). The EBUSY and refused-write checks apply to every session run, the repeated ones too, and the FAIL names the session.
- Only one ETR is driven; a second ETR wired to the CTCU is not run in parallel (open gap, see PR body).

## Standalone usage

```sh
cd Runner/suites/Kernel/DEBUG/ETR_Byte_Counter_Interrupt_Concurrency
./run.sh [options]
cat ETR_Byte_Counter_Interrupt_Concurrency.res
```

The runner needs root, python3 and the debug build. It prints every step, the sampled values and the verdict evidence to stdout and does not need LAVA, the controller or a network. Parameters (YAML param = option, same defaults):

- `CLIENTS` = `--clients` (default null, the runner uses auto: one opener and one writer per online CPU): overlapping open clients and attribute writers
- `LOAD_CPUS` = `--load-cpus` (default null, the runner uses auto: every online CPU but the source CPU): other CPUs kept busy during the run
- `BUFFER_SIZE` = `--buffer-size` (default "0x1000000"): ETR buffer size in bytes
- `DURATION` = `--duration` (default "10"): traced seconds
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
