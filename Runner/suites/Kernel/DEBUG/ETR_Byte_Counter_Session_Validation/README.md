Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# ETR_Byte_Counter_Session_Validation

Debug build validation of the byte-cntr read session lifecycle of /dev/tmc_etrN: second open refused with EBUSY while a session is open, irq_enabled change refused during the session, a reader killed by SIGTERM releases the session, repeated open/read/close cycles each return data within a bounded time, and the reader sees the end of the trace after the stop. Needs the posted byte-cntr series (FROMLIST). Debug build only.

## What is validated

- The first session opens while irq_enabled=1, the path is enabled and buffer_size is at least 1 MiB.
- A second open of the node returns EBUSY (`tmc_read_prepare_byte_cntr`: `byte_cntr_data->reading`), and a write of `irq_enabled<port>=0` is refused during the session.
- A reader killed by SIGTERM leaves the read within 10 s and the next open succeeds; N open/read/close cycles each return data within `--cycle-timeout`.
- After the trace stops the reader gets end of file (the series ends the byte-cntr read once the sink leaves sysfs mode), bounded at 20 s so a freeze is a FAIL.

## Standalone usage

```sh
cd Runner/suites/Kernel/DEBUG/ETR_Byte_Counter_Session_Validation
./run.sh [options]
cat ETR_Byte_Counter_Session_Validation.res
```

The runner needs root, python3 and the debug build. It prints every step, the sampled values and the verdict evidence to stdout and does not need LAVA, the controller or a network. Parameters (YAML param = option, same defaults):

- `CYCLES` = `--cycles` (default "5"): open/read/close cycles
- `BUFFER_SIZE` = `--buffer-size` (default "0x1000000"): ETR buffer size in bytes
- `CYCLE_TIMEOUT` = `--cycle-timeout` (default "20"): seconds a cycle may wait for data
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
