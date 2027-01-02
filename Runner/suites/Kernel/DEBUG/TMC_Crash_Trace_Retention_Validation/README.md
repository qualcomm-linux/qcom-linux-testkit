Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# TMC_Crash_Trace_Retention_Validation

Build: Debug build required (debug.config + qcom_debug.config). PRD: PR40252.

DESTRUCTIVE (panics the target; use a fresh_boot unit). `arm` enables a TMC sink and a source, sets `download_mode` off and reboot mode warm, records state and schedules a sysrq panic. `verify` (after the boot) needs a new boot id and each crash_tmc node with at least MIN_BYTES data bytes that are not 0x00/0xff, stable across reads. Regions missing with the driver present: FAIL naming qualcomm-linux/kernel#1779 and no crash. Arm records each node's pre-crash checksum, and verify requires the retained content to differ from it. An arm that ends without a crash (missing sink or source, unwritable sysrq, prerequisites) records ARM_RESULT and its reason in the state dir and publishes the final result; verify then repeats that verdict, or FAILs when no arm record exists. Arm clears any stale state at start. The Memory Dump V2 ETF arm is a separate suite.

Known limit: qualcomm-linux/kernel#1773 (lemans panic enters RAM dump even with download_mode off) prevents the target returning on affected boards.

Image matrix: debug image ships the CoreSight TMC driver; the crash_tmc
driver is carried downstream/FROMLIST, so the suites detect it at runtime.
Base, overlay, RT and native distros: not validated (debug build only).

## Standalone usage

```
cd Runner/suites/Kernel/DEBUG/TMC_Crash_Trace_Retention_Validation
./run.sh --help
./run.sh --phase arm --state-dir /var/tmp/TMC_Crash_Trace_Retention_Validation
# the target panics and reboots; log in again, then:
./run.sh --phase verify --state-dir /var/tmp/TMC_Crash_Trace_Retention_Validation
```
The arm phase publishes `TMC_Crash_Trace_Retention_Validation_Arm.res`; only
verify (or a prerequisite FAIL/SKIP without a crash) publishes
`TMC_Crash_Trace_Retention_Validation.res`. LAVA: `testkit.reboot` mode warm,
a login boot after the arm step, then the verify definition.
