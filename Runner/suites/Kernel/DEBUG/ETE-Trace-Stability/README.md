Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# ETE Trace Stability

Repeats an Armv9 Embedded Trace Extension (ETE) sysfs trace session for a
bounded number of captures or seconds and checks every capture and the
system across the run.

The test picks one ETE source on a schedulable CPU that reaches a
sysfs-readable sink (`--source` selects another) and, when the sink is an
ETR, sets its buffer to `--buffer-size` so every capture is decoded quickly.
Each capture, done by the shared `coresight_capture`:

1. holds the traced CPU out of power-down idle (see ETE-Trace-Capture);
2. enables the sink and the source, runs a finite workload pinned to the
   CPU, disables the source and reads the sink.

Each capture must hold data for the source's trace ID containing an ETE
alignment synchronization packet. After each capture the source and sink
must read disabled and the CPU's idle states must be back to their original
values. The run stops at the first failing capture and reports it.

Every `--health-every` captures and at the end, allocated file handles,
slab, kernel-held memory and the task count must stay within the limits, and the
source and the sink's character device must still be registered. The kernel
log must have no CoreSight fault blocks or CoreSight device errors. The
`timeout while waiting for TMC to be Ready` message of an ETF is
qualcomm-linux/kernel#1726 and is reported as a warning.

When no ete device is registered, every CPU trace source's TRCDEVARCH must
report ETMv4: the SoC has no ETE and the test SKIPs (etm_trace,
CoreSight-Multi-Source-Trace-Concurrency and CoreSight-Trace-Throughput-KPI
cover ETMv4). A source that reports ETE under another name, or an
unreadable or unknown architecture, FAILs. Without a CoreSight bus the test
SKIPs only when the live device tree has no enabled `arm,coresight-*` node,
and FAILs when it has such nodes that the kernel did not register.

## Prerequisites

- A debug build with CoreSight (meta-qcom `DEBUG_BUILD=1`), an ETE trace
  unit registered as `ete<N>` (from an `arm,embedded-trace-extension` node
  or a memory-mapped trace unit the etm4x driver identifies as ETE, as on
  Glymur) with an ATB path to a TMC sink, and root.

## Usage

```sh
cd Runner/suites/Kernel/DEBUG/ETE-Trace-Stability
./run.sh --duration 120
./run.sh --iterations 200 --duration 0 --source ete2
```

| Option | Default | Meaning |
|---|---|---|
| `--iterations N` | 0 (no limit) | Captures to run |
| `--duration S` | 120 | Seconds to run, the first limit reached stops the run |
| `--source eteN` | first usable ETE | Source to trace |
| `--buffer-size BYTES` | 0x10000 | ETR buffer size while the sink is an ETR, restored afterwards |
| `--health-every N` | 10 | Captures between resource checks |
| `--max-file-growth N`, `--max-task-growth N`, `--max-slab-growth-kb N`, `--max-kernel-growth-kb N` | 256, 32, 16384, 65536 | Allowed resource growth |

Evidence is written under `results/ETE-Trace-Stability/`: `iterations.tsv`
(per-capture time, bytes, trace ID and source bytes), the failing capture's
directory and the kernel log window.
