Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# STM Trace Marker ETR Concurrency

Debug build validation. Same route as STM-Trace-Marker-ETR-Sinks (ftrace STM
source linked to the STM, one sink enabled, sink read afterwards), but
`--workers` writer processes (default: online CPUs, 2 to 8) write
`trace_marker` at the same time, each with its own share of `--markers`
lines (default 800 in total, so the export fits a 64 KiB ETF). Writer
`<w>` tags its lines `STM_TEST_W<ww>_<n>`. Every writer PID is waited for.
Per sink the test asserts:

- every writer finished all its writes (no write error, no lost process);
- the sink read holds at least `--min-bytes` bytes (default 16 per marker)
  with frames for the STM trace ID;
- the STP stream of that trace ID holds every line of every writer when the
  sink did not wrap, and at least one line of each writer when it did (see
  STM-Trace-Marker-ETR-Sinks for the search, the missing-number report and
  the marker count lowered to fit a small sink such as an 8 KiB ETF);
- sink and STM read `0` afterwards and no CoreSight kernel fault was logged.

Only one sink is active at a time: the ftrace STM source has a single link
and the STM route selects one sink, so overlap is on the writer side.

## Standalone usage

    cd Runner/suites/Kernel/DEBUG/STM-Trace-Marker-ETR-Concurrency
    ./run.sh [--workers N] [--markers N] [--settle S] [--min-bytes B] [--sink NAME]

Needs root and a debug build. SKIP conditions and CTCU handling are those of
STM-Trace-Marker-ETR-Sinks (no ETR reachable, components active, no ftrace STM
source). Evidence is under `results/`.
