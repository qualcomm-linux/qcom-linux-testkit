Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# TMC_Crash_Trace_Region_Validation

Build: Debug build. PRD: PR40252. Level: Functional. No crash is triggered.

For each bound TMC (`/sys/bus/coresight/devices/tmc_etr*`, `tmc_etf*`) whose
DT node names the `tracedata` and `metadata` regions: each `memory-region`
phandle resolves to a reserved-memory node with a nonzero size, and an ETR
offers `resrv` in `buf_modes_available` (the driver mapped the region).
`/dev/crash_tmc_*` nodes, present only after a retained crash, must be
character devices. FAIL naming qualcomm-linux/kernel#1779 when the TMC driver
is bound and no TMC node names both regions; FAIL when TMC DT nodes are
enabled but no TMC device is bound. SKIP (`--required 1` FAILs) when the
target has no TMC or the kernel has no crash-data code (`tmc_crashdata_open`
absent from kallsyms).

Image matrix: the crash-data code is part of the CoreSight TMC driver
(`CONFIG_CORESIGHT_LINK_AND_SINK_TMC`, arm64 defconfig), so every Yocto image
ships it; what it needs is a TMC DT node that names the `tracedata` and
`metadata` reserved-memory regions in `memory-region-names`. No QLI DT does
yet (qualcomm-linux/kernel#1779). Validated on the debug build; native
distros are not validated.

## Standalone usage

```
cd Runner/suites/Kernel/DEBUG/TMC_Crash_Trace_Region_Validation
./run.sh --help
./run.sh [--required 0|1]
```
Result: `TMC_Crash_Trace_Region_Validation.res`.
