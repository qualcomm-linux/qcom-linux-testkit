Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# DCC Capture KPI

Debug build validation. Enables one free DCC link list reading one GCC GPLL0
mode word, runs `WARMUP` triggers, then times `SAMPLES` software trigger
writes (microseconds, includes shell and debugfs overhead). Prints a sample
table and min/median/max, saved under `results/`. `MAX_MEDIAN_US` is an
optional goal; without it the test passes when the measurement is valid.

SKIP: no DCC interface, no free list, no GCC node, or `date +%s%N` missing.

## Measurement note

`trigger_us` is an end-to-end shell figure: the debugfs trigger write plus the
spawn of one `date` process inside the timed interval. It is suitable for
comparing builds and for catching large regressions, not as a raw driver
latency. Set `MAX_MEDIAN_US` with that overhead in mind.
