Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# ETE Trace Capture

Validates kernel support for the Armv9 Embedded Trace Extension (ETE). The
CoreSight `etm4x` driver registers a trace unit as `ete<cpu>` when its
`TRCDEVARCH` reports ETE. This covers system-register trace units described as
`arm,embedded-trace-extension` and memory-mapped units described as
`arm,primecell`, for example on Glymur.

The test:

1. Reads `mgmt/trcdevarch` of every CPU trace source on a schedulable CPU.
   Each `ete<cpu>` source must report the ETE architecture (`0x47705a13`
   under the architecture ID mask), and an `etm<cpu>` source must not. Each
   enabled `arm,embedded-trace-extension` node must have a source, unless
   CPUs are offline.
2. Captures a short CPU workload through sysfs from the first idle ETE whose
   CPU is schedulable and whose route reaches a readable sink, or from
   `--source`. While tracing, that CPU's cpuidle states deeper than WFI are
   disabled, because a power-down idle state can power off the trace logic.
   They are restored afterwards. Disabling cpuidle for ETM/ETE tracing is the
   documented requirement, see the CoreSight ETM trace guide
   (https://github.com/dragonwing-docs/kernel-guide/pull/54) and
   qualcomm-linux/kernel#1698.
3. Reads the trace ID from `mgmt/trctraceid` while the source is enabled,
   then decodes the formatter frames. The stream for that ID must contain an
   alignment synchronization packet.
4. Restores the controls it changed. Fails on warnings, oopses or `BUG:`
   blocks attributed to a CoreSight driver, or on CoreSight device errors,
   in the kernel log. The `timeout while waiting for TMC to be Ready`
   message of an ETF is qualcomm-linux/kernel#1726 and is reported as a
   warning.

A TRBE is only logged, because TRBE is used through perf, not sysfs.

```sh
cd Runner
./run-test.sh ETE-Trace-Capture
./run.sh --source ete0
```

## Prerequisites

- `CONFIG_CORESIGHT_SOURCE_ETM4X` and a TMC sink.
- An Armv9 SoC with ETE trace units, for example Kaanapali or Glymur.
- `taskset`.

## Results

- `PASS`: every ETE source reports the ETE architecture, and its capture has
  an aligned stream for its trace ID.
- `FAIL`: an ETE node has no source, a source's architecture does not match
  its name, `TRCDEVARCH` is unreadable, the trace ID is missing, or the stream
  is empty or has no alignment packet.
- `SKIP`: no `ete` source is registered and every CPU trace source reports
  ETMv4 in `TRCDEVARCH` (ETMv4 CPU trace is covered by `etm_trace`), the SoC
  has no CoreSight, or no idle ETE route reaches a readable sink, for example
  when another trace session is active. The architecture checks alone never
  give `PASS`.

Evidence is kept under `results/ETE-Trace-Capture/`.
