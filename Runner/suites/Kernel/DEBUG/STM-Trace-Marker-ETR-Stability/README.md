Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# STM Trace Marker ETR Stability

Debug build validation. Repeats the ftrace to STM capture of
STM-Trace-Marker-ETR-Sinks, `--iterations` times per reachable sink (ETF and
every ETR), or until `--duration` seconds passed when that is larger. After
each capture an ETR's retained buffer is released by reading it disabled.

Each iteration asserts the sink bound and present, at least `--min-bytes` bytes
with STM trace ID frames, sink and STM disabled afterwards and no CoreSight
kernel fault. The first failing iteration stops the run and is reported.
At the end the test shell's file descriptors must not have grown; MemAvailable
and process counts are reported, and MemAvailable must not drop by more than
`--max-mem-drop-kb` when that is above 0 (default: report only, no limit is
invented without data). A per-iteration table is printed and saved as
`results/.../iterations.tsv`.

## Standalone usage

    cd Runner/suites/Kernel/DEBUG/STM-Trace-Marker-ETR-Stability
    ./run.sh [--iterations N] [--duration S] [--markers N] [--settle S] \
             [--min-bytes B] [--max-mem-drop-kb KB] [--sink NAME]

Needs root and a debug build. SKIP conditions are those of
STM-Trace-Marker-ETR-Sinks (no ETR reachable, components already active, no
ftrace STM source). Defaults finish within a few minutes.
