Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# ETR_Byte_Counter_Stream_Integrity

Debug build validation of the byte-cntr read of a TMC-ETR across buffer switches: a 1 MiB ETR buffer is switched while the CPU trace streams through /dev/tmc_etrN; the streamed bytes plus the last buffer must be whole 16-byte formatter frames, decode to the source trace ID with an alignment synchronization packet, raise no data overwrite warning and cover the bytes the CTCU interrupts counted. Needs the posted byte-cntr series (FROMLIST). Debug build only.

## What is validated

- One traced session with a 1 MiB ETR buffer (the byte counter minimum), so the reader switches buffers many times during the run.
- The streamed bytes and the generic read of the last buffer must be whole 16-byte formatter frames, decode to the source trace ID with an alignment synchronization packet at both ends of the stream, and cover the bytes the CTCU counted.
- The kernel log must not contain the driver message `Data overwrite happened` (coresight-ctcu-byte-cntr.c, tmc_byte_cntr_get_data).

## Standalone usage

```sh
cd Runner/suites/Kernel/DEBUG/ETR_Byte_Counter_Stream_Integrity
./run.sh [options]
cat ETR_Byte_Counter_Stream_Integrity.res
```

The runner needs root, python3 and the debug build. It prints every step, the sampled values and the verdict evidence to stdout and does not need LAVA, the controller or a network. Parameters (YAML param = option, same defaults):

- `BUFFER_SIZE` = `--buffer-size` (default "0x100000"): ETR buffer size in bytes, at least 1 MiB
- `DURATION` = `--duration` (default "10"): traced seconds
- `WINDOW` = `--window` (default "524288"): bytes decoded at each end of the stream
- `TOLERANCE_PCT` = `--tolerance-pct` (default "30"): accepted deviation of the interrupt count, percent
- `ABS_TOLERANCE` = `--abs-tolerance` (default "2"): accepted deviation in interrupts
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
