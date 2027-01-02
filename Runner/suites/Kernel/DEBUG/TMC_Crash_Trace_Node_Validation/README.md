Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# TMC_Crash_Trace_Node_Validation

Build: Debug build. PRD: PR40252. Level: Functional.

DESTRUCTIVE phased suite (panics or reboots the target; use a fresh_boot
unit). `/dev/crash_<tmc>` is registered only on the boot after a crash that
left a valid record, so the arm phase selects `resrv` on a TMC ETR whose DT
node names both regions (the panic sync saves only a resrv buffer and AUTO
never selects it), enables it and a trace source, sets `download_mode` off and
reboot mode warm and schedules a sysrq panic. When the target cannot retain
trace the arm records why and reboots without a crash; verify then publishes
that result. Verify needs a new boot id and the armed sink's crash node.

Checks after the crash, for each `/dev/crash_tmc_*` node: two reads of up to
READ_BYTES are identical, a write is rejected (the node has no write
operation; its mode bits are the misc default 0600 and prove nothing) and
leaves the content unchanged, and no TMC/CoreSight kernel fault.
SKIP when the target has no TMC, the kernel has no crash-data code or the DT
lacks the regions (qualcomm-linux/kernel#1779; TMC_Crash_Trace_Region_Validation
FAILs on that).

Image matrix: the crash-data code is part of the CoreSight TMC driver
(`CONFIG_CORESIGHT_LINK_AND_SINK_TMC`, arm64 defconfig), so every Yocto image
ships it; what it needs is a TMC DT node that names the `tracedata` and
`metadata` reserved-memory regions in `memory-region-names`. No QLI DT does
yet (qualcomm-linux/kernel#1779). Validated on the debug build; native
distros are not validated.

## Standalone usage

```
cd Runner/suites/Kernel/DEBUG/TMC_Crash_Trace_Node_Validation
./run.sh --help
./run.sh --phase arm --state-dir /var/tmp/TMC_Crash_Trace_Node_Validation
# the target panics (or reboots) and comes back; log in again, then:
./run.sh --phase verify --state-dir /var/tmp/TMC_Crash_Trace_Node_Validation
```
`--phase auto` (the default) arms without an arm record and verifies with one.
The arm phase publishes `TMC_Crash_Trace_Node_Validation_Arm.res`; verify publishes `TMC_Crash_Trace_Node_Validation.res`. LAVA:
`testkit.reboot` mode warm, a login boot after the arm step, then the verify
definition.
