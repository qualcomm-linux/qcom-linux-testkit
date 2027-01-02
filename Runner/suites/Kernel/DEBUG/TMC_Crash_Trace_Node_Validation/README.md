Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# TMC_Crash_Trace_Node_Validation

Build: Debug build required (debug.config + qcom_debug.config). PRD: PR40252.

Reads each /dev/crash_tmc_* node twice (identical), checks from the mode bits that the node is not owner-writable (no write probe, so retained data cannot be damaged; the crash_tmc node exposes a reserved-memory snapshot read-only), scans for TMC/CoreSight kernel faults. SKIPs when the driver or the regions are absent.

Expected outcome per image: debug image without the crash_tmc driver or
regions (current QLI DTs, qualcomm-linux/kernel#1779): SKIP; with driver and
regions: PASS; debug image where the driver exists but a node is missing: FAIL.
Region and Retention FAIL by design in the driver-without-regions case.

Image matrix: debug image ships the CoreSight TMC driver; the crash_tmc
driver is carried downstream/FROMLIST, so the suites detect it at runtime.
Base, overlay, RT and native distros: not validated (debug build only).

## Standalone usage

```
cd Runner/suites/Kernel/DEBUG/TMC_Crash_Trace_Node_Validation
./run.sh --help
./run.sh [--read-bytes N]
```
Result: `TMC_Crash_Trace_Node_Validation.res`.
