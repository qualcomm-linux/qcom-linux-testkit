Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# TMC_Crash_Trace_Retention_Validation

Build: Debug build. PRD: PR40252. Level: Functional.

DESTRUCTIVE phased suite (panics or reboots the target; use a fresh_boot
unit). `/dev/crash_<tmc>` is registered only on the boot after a crash that
left a valid record, so the arm phase selects `resrv` on a TMC ETR whose DT
node names both regions (the panic sync saves only a resrv buffer and AUTO
never selects it), enables it and a trace source, sets `download_mode` off and
reboot mode warm and schedules a sysrq panic. When the target cannot retain
trace the arm records why and reboots without a crash; verify then publishes
that result. Verify needs a new boot id and the armed sink's crash node.

Checks after the crash: `/dev/crash_<sink>` holds at least MIN_BYTES bytes
that are not 0x00/0xff, two reads are identical, the content differs from a
record present before the arm (when there was one), and no TMC/CoreSight
kernel fault. Missing regions: FAIL naming qualcomm-linux/kernel#1779, no
crash. The Memory Dump V2 ETF arm is a separate suite.

Known limit: qualcomm-linux/kernel#1773 (lemans panic enters RAM dump even
with download_mode off) prevents the target returning on affected boards.

Image matrix: the crash-data code is part of the CoreSight TMC driver
(`CONFIG_CORESIGHT_LINK_AND_SINK_TMC`, arm64 defconfig), so every Yocto image
ships it; what it needs is a TMC DT node that names the `tracedata` and
`metadata` reserved-memory regions in `memory-region-names`. No QLI DT does
yet (qualcomm-linux/kernel#1779). Validated on the debug build; native
distros are not validated.

## Standalone usage

```
cd Runner/suites/Kernel/DEBUG/TMC_Crash_Trace_Retention_Validation
./run.sh --help
./run.sh --phase arm --state-dir /var/tmp/TMC_Crash_Trace_Retention_Validation
# the target panics (or reboots) and comes back; log in again, then:
./run.sh --phase verify --state-dir /var/tmp/TMC_Crash_Trace_Retention_Validation
```
`--phase auto` (the default) arms without an arm record and verifies with one.
The arm phase publishes `TMC_Crash_Trace_Retention_Validation_Arm.res`; verify publishes `TMC_Crash_Trace_Retention_Validation.res`. LAVA:
`testkit.reboot` mode warm, a login boot after the arm step, then the verify
definition.
