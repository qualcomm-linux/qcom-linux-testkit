Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# ETR-STM-Wrap-Stability

Debug build validation (distro=debug) of repeated STM-fed TMC-ETR buffer wraps.

```sh
cd Runner/suites/Kernel/DEBUG/ETR-STM-Wrap-Stability
./run.sh [--buffer-sizes LIST] [--modes LIST] [--iterations N] [--duration S] [--time-budget S] [--mem-drift-kb N] [--overshoot N] [--sink NAME]
cat ETR-STM-Wrap-Stability.res
```

## Standalone usage

Run as root on the target without LAVA. YAML params map to the options with the
same defaults: `BUFFER_SIZES` (`0x100000`), `MODES` (`flat,tmc-sg`),
`ITERATIONS` (8 per ETR, size and mode), `DURATION` (0, no limit),
`TIME_BUDGET` (840 s), `MEM_DRIFT_KB` (0, report only), `OVERSHOOT` (2),
`SINK`. The CI default takes at most about 12 minutes on the slowest board
with two ETRs; ETR-STM-Buffer-Wrap covers the 4 MiB buffer once per mode. For
a soak, raise `ITERATIONS`, add sizes such as `0x400000`, and raise
`TIME_BUDGET` with them.

An iteration that could end past `--time-budget` seconds of run time (setup
included, sized by the longest iteration so far) is not started: the run
records a FAIL naming the iteration it stopped before and the time used, and
still publishes its verdict. `--duration` stops starting iterations without a
FAIL.

## What is checked

Each iteration runs the wrap check of ETR-STM-Buffer-Wrap (read exactly the
buffer size, STM trace ID present, no SMMU or CoreSight fault) and then samples
the test shell's open file descriptors, the process count and MemAvailable,
printed per iteration and kept in `resource-samples.txt`. FAIL when:

- an iteration fails its wrap check (the first failing iteration is named);
- the shell's descriptor count differs from the first iteration;
- the ETR or its character device disappears;
- MemAvailable fell by more than `--mem-drift-kb` (only when above 0, because
  system-wide memory is shared with other work).

Iterations of one size run consecutively, so the buffer is reallocated when the
size or mode changes. kmemleak is not read.

## SKIP conditions

No CoreSight bus, STM, STP policy, ETR or route; not root; trace components
already active; requested modes not offered.
