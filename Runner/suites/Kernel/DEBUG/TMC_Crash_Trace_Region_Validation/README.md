Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# TMC_Crash_Trace_Region_Validation

Build: Debug build required (debug.config + qcom_debug.config). PRD: PR40252.

Checks the crash_tmc driver evidence, the tracedata and metadata reserved-memory nodes (nonzero size) and the /dev/crash_tmc_* nodes. Driver present with a missing region: FAIL naming qualcomm-linux/kernel#1779. Driver absent: SKIP (`--required 1` FAILs). No crash is triggered.

Image matrix: debug image ships the CoreSight TMC driver; the crash_tmc
driver is carried downstream/FROMLIST, so the suites detect it at runtime.
Base, overlay, RT and native distros: not validated (debug build only).

## Standalone usage

```
cd Runner/suites/Kernel/DEBUG/TMC_Crash_Trace_Region_Validation
./run.sh --help
./run.sh [--required 0|1]
```
Result: `TMC_Crash_Trace_Region_Validation.res`.
