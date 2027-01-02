Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# TMC_Crash_Trace_Node_Stability

Build: Debug build required. PRD: PR40252. Level: Stability.

Reads each node ITERATIONS times (default 50); checks identical data, MemAvailable drop (`--max-mem-drop-kb`, default 8192, whole-system noise bound), new kmemleak reports (when debugfs kmemleak exists) and TMC/CoreSight faults.
SKIPs when the crash_tmc driver is absent or its tracedata/metadata regions are
missing (qualcomm-linux/kernel#1779 is reported by TMC_Crash_Trace_Region_Validation).
Does not crash the target. Debug image only; other images and native distros
are not validated.

## Standalone usage

```
cd Runner/suites/Kernel/DEBUG/TMC_Crash_Trace_Node_Stability
./run.sh --help
```
Result: `TMC_Crash_Trace_Node_Stability.res`.
