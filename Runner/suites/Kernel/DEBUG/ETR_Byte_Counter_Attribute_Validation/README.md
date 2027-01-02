Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# ETR_Byte_Counter_Attribute_Validation

Debug build validation of the CTCU irq_enabled<port> ABI of the byte counter: read back of 0 and 1, invalid values refused, a change refused while the byte counter is armed by an enabled trace path, no CTCU interrupts with irq_enabled=0 and none for an ETR buffer below 1 MiB, with an armed control run that must raise interrupts. Needs the posted byte-cntr series (FROMLIST). Debug build only.

## What is validated

- Read back of `irq_enabled<port>` for 0 and 1 in both directions; non-numeric values are refused and leave the value.
- A control run with a 16 MiB buffer must raise CTCU interrupts, otherwise the following no-interrupt cases are not decided. A control that traces fewer than two blocks is run once more at four times `--duration`; if it still has too little trace the suite FAILs naming the bytes traced and the checks it could not run.
- With the trace path enabled and the byte counter armed, a write of 0 must be refused (ABI text of the series) and the value stays 1; it is accepted after the path is disabled.
- `irq_enabled=0` and a buffer below 1 MiB (`BYTE_CNTR_MIN_BUF_SIZE`) must raise no CTCU interrupt while trace data is flowing.

## Standalone usage

```sh
cd Runner/suites/Kernel/DEBUG/ETR_Byte_Counter_Attribute_Validation
./run.sh [options]
cat ETR_Byte_Counter_Attribute_Validation.res
```

The runner needs root, python3 and the debug build. It prints every step, the sampled values and the verdict evidence to stdout and does not need LAVA, the controller or a network. Parameters (YAML param = option, same defaults):

- `DURATION` = `--duration` (default "5"): traced seconds per run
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
