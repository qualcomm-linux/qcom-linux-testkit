Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# CoreSight Source x Sink Matrix Stability

## Overview
Repeats the source x sink matrix of `CoreSight-Source-Sink-Matrix` (same pair procedure and pass criteria) for `ITERATIONS` iterations (default 20), or, when `DURATION` is above 0, until the iteration that ends past `DURATION` seconds (`ITERATIONS` is then not a cap; the stop reason is logged), a long-running tracing session as a product uses it. `--max-seconds` (default 900, 0 disables) starts no iteration that could end past that run time, judged by the longest iteration so far, so the verdict is published inside the 20 minute LAVA test timeout; the verdict then covers the iterations that ran and the stop reason is logged. When the budget fits only one iteration the run FAILs, because no repetition was checked: raise `--max-seconds` or narrow `--sources`, `--sinks` or `--decode-bytes`.

Every iteration asserts:
- each pair still enables, reads back and produces data with its trace ID (the first failing iteration is named in the log);
- the test shell holds the same number of file descriptors as after the first (warm-up) iteration (a FAIL lists the targets held more and less often than then, `shell_fd_added`);
- the set of registered CoreSight devices is unchanged;
- the kernel logged no CoreSight error during that iteration (window by `kernel_log_mark`).

After the run, `kernel_kb` and `sunreclaim_kb` of the per-iteration `system_resource_snapshot` series are judged with `system_resource_trend_growth`: with `--max-growth-kb` above 0 only steady growth (median and trimmed mean per iteration both above the limit) fails, one-off drops do not. MemAvailable is logged only. Every iteration prints its snapshot line.

## Build requirement
Debug build validation only (`distro=debug`).

## Usage
```
./run.sh [--iterations N] [--duration SECS] [--max-seconds SECS] [--include-tpdm 0|1] [--sources LIST] [--sinks LIST] [--workload N] [--stm-messages N] [--decode-bytes N] [--max-growth-kb N]
```
YAML parameters: `ITERATIONS` (20), `DURATION` (0, run ITERATIONS), `MAX_SECONDS` (900), `INCLUDE_TPDM` (0), `SOURCES`, `SINKS`, `WORKLOAD` (10000), `STM_MESSAGES` (64), `DECODE_BYTES` (262144, see CoreSight-Source-Sink-Matrix), `MAX_GROWTH_KB` (0). With 0 the kernel_kb and sunreclaim_kb trends are only reported on the console; no limit has been derived from board data yet, so set a goal explicitly once LAVA series exist. `--iterations` must be at least 2, and a `--duration` above `--max-seconds` is rejected, because the time budget would end the run first. A run that completes fewer than 2 iterations FAILs for every stop reason; a run cut short by the budget names the completed and requested iterations.

## Standalone usage
As root on the target: `cd Runner/suites/Kernel/DEBUG/CoreSight-Source-Sink-Matrix-Stability && ./run.sh --iterations 20`. The verdict is in `CoreSight-Source-Sink-Matrix-Stability.res`, evidence under `results/CoreSight-Source-Sink-Matrix-Stability/run-*` (per-iteration pair logs, `matrix.txt`, `resource-series.txt`, kernel windows). At the end the console gets a compact matrix summary, one line per source -> sink pair with its PASS, FAIL and SKIP counts and every non-PASS row in full (up to 60), instead of one row per pair run; each pair run is already logged live as it finishes.

## SKIP conditions
No CoreSight bus described, no source reaching a sink, components already active, not root, or no pair ran. A FAIL is never replaced by a later SKIP.

## License
SPDX-License-Identifier: BSD-3-Clause
