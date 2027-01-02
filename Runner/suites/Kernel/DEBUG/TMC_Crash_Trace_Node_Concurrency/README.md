Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# TMC_Crash_Trace_Node_Concurrency

Build: Debug build required. PRD: PR40252. Level: Concurrency.

Starts READERS parallel readers per /dev/crash_tmc_* node (default: online CPUs, max 8, detected on the DUT) and compares each with a reference read.
SKIPs when the crash_tmc driver is absent or its tracedata/metadata regions are
missing (qualcomm-linux/kernel#1779 is reported by TMC_Crash_Trace_Region_Validation).
Does not crash the target. Debug image only; other images and native distros
are not validated.

## Standalone usage

```
cd Runner/suites/Kernel/DEBUG/TMC_Crash_Trace_Node_Concurrency
./run.sh --help
```
Result: `TMC_Crash_Trace_Node_Concurrency.res`.
