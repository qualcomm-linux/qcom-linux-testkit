Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# ETE Trace Capture

Validates kernel support for the Armv9 Embedded Trace Extension (ETE), which
the CoreSight `etm4x` driver handles for `arm,embedded-trace-extension`
nodes.

The test:

1. Finds the enabled ETE nodes in the runtime device tree. Each node must
   register an `ete<cpu>` CoreSight source whose `mgmt/trcdevarch` reports the
   ETE architecture (`0x47705a13` under the architecture ID mask). A missing
   source is a failure unless CPUs are offline.
2. Captures a short CPU workload through sysfs from the first idle ETE whose
   CPU is schedulable and whose route reaches a readable sink, or from
   `--source`. While tracing, that CPU's cpuidle states deeper than WFI are
   disabled, because a power-down idle state can power off the trace logic.
   They are restored afterwards.
3. Reads the trace ID from `mgmt/trctraceid` while the source is enabled,
   then decodes the formatter frames. The stream for that ID must contain an
   alignment synchronization packet.
4. Restores the controls it changed. Fails on trace errors, oopses or `BUG:`
   lines in the kernel log.

A TRBE is only logged, because TRBE is used through perf, not sysfs.

```sh
cd Runner
./run-test.sh ETE-Trace-Capture
./run.sh --source ete0
```

## Prerequisites

- `CONFIG_CORESIGHT_SOURCE_ETM4X` and a TMC sink.
- An Armv9 SoC whose device tree describes ETE, for example Kaanapali.
- `taskset`.

## Results

- `PASS`: every ETE source reports the ETE architecture, and its capture has
  an aligned stream for its trace ID.
- `FAIL`: an ETE node has no source, the architecture is wrong, the trace ID
  is missing, or the stream is empty or has no alignment packet.
- `SKIP`: the device tree has no ETE (ETMv4 CPU trace is covered by
  `etm_trace`), or no idle ETE route reaches a readable sink.

Evidence is kept under `results/ETE-Trace-Capture/`.
