Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# TraceNoC TPDM Trace Stability

Repeats the TPDM integration-test capture of TraceNoC-TPDM-Trace-Capture on
one TPDM to TraceNoC route, to check that the route keeps delivering data
and releases its components on every session.

The test finds the TPDMs with an `integration_test` control that feed a
registered TraceNoC (loading `coresight-tnoc` when needed) and uses the first
one with a readable sink downstream, or the one named by `--tpdm`. Only that
route is exercised: enabling TPDMs route after route has reset glymur and
sm8750 boards, so the run is bounded by `--iterations` (default 10).

1. A control capture enables the route without integration-test writes, so
   the TraceNoC's own packets are not counted as test data.
2. Each capture enables the sink and the TPDM, writes `integration_test`
   five times, disables the TPDM and reads the sink. The data for the
   route's trace ID (the TraceNoC `traceid`, or the single trace ID that grew
   when none is exported) must exceed the control by the test-data volume.
   The first capture tries value 1 (64-bit) and then 2 (32-bit) transfers,
   later captures repeat the value that worked.
3. The TPDM and the sink must read disabled after each capture.

The run stops at the first failing capture and reports it. File handles,
slab, kernel-held memory and tasks are checked every `--health-every` captures and
at the end, and the kernel log must have no CoreSight fault blocks or
device errors. The `timeout while waiting for TMC to be Ready` message of an
ETF is qualcomm-linux/kernel#1726 and is reported as a warning.

## Prerequisites

- A debug build with CoreSight (meta-qcom `DEBUG_BUILD=1`), an enabled
  `qcom,coresight-tnoc` or `qcom,coresight-itnoc` node fed by a TPDM, a
  readable sink downstream, and root.

## Usage

```sh
cd Runner/suites/Kernel/DEBUG/TraceNoC-TPDM-Trace-Stability
./run.sh
./run.sh --iterations 50 --tpdm tpdm@111a6000
```

| Option | Default | Meaning |
|---|---|---|
| `--iterations N` | 10 | Test captures to run |
| `--duration S` | 0 (no limit) | Seconds to run, the first limit reached stops the run |
| `--tpdm NAME` | first route with a sink | TPDM by CoreSight device or DT node name (YAML `TPDM`) |
| `--health-every N` | 5 | Captures between resource checks |
| `--max-file-growth N`, `--max-task-growth N`, `--max-slab-growth-kb N`, `--max-kernel-growth-kb N` | 256, 32, 16384, 65536 | Allowed resource growth |

Evidence is written under `results/TraceNoC-TPDM-Trace-Stability/`: the
routes, the control capture, `iterations.tsv`, the failing capture's
directory and the kernel log window.
