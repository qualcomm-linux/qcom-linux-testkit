Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# TraceNoC TPDM Trace Capture

Validates HLOS support for the Qualcomm Trace Network On Chip (TraceNoC), the
CoreSight link that merges trace from subsystem TPDMs and tags it with its own
trace ID.

The test:

1. Finds the enabled `qcom,coresight-tnoc` and `qcom,coresight-itnoc` nodes
   in the runtime device tree. It loads `coresight-tnoc` when no `traceNoc`
   device is registered, and unloads it again at the end.
2. Requires each node to have a registered `traceNoc<N>` CoreSight device,
   and logs the bound driver.
3. Finds TPDMs whose output connects directly to a TraceNoC, and a readable
   sink downstream of that TraceNoC.
4. Captures the route: a control run that enables the idle sink and TPDM
   without test data, then a run with five TPDM `integration_test` writes of
   `1` (64-bit transfers). When that run carries no test data, a run with
   writes of `2` (32-bit transfers) follows, and either width delivering the
   data passes. Each run disables the TPDM and reads the sink.
5. Decodes the CoreSight formatter frames. Each `integration_test` write
   emits ten ATB transfers of at least 32 bits, so the test run must hold at
   least 200 bytes more than the control run for the route's trace ID. That
   ID is the TraceNoC `traceid`, or for an interconnect TraceNoC without one,
   the `traceid` of the nearest downstream TraceNoC. When neither exists,
   exactly one trace ID must have grown by that amount.
   Only the first route with a readable sink is exercised, or the route
   chosen with `--tpdm`. Enabling further TPDMs one after another has
   reset Glymur and SM8750 boards, so a failed capture on that route is a
   FAIL and no other route is tried. Only routes whose TPDM or sink is
   already in use are passed over.
6. Restores the source and sink controls it changed. Fails on warnings,
   oopses or `BUG:` blocks attributed to a CoreSight driver, or on
   CoreSight device errors, in the kernel log. The `timeout while waiting
   for TMC to be Ready` message of an ETF is qualcomm-linux/kernel#1726 and
   is reported as a warning.

```sh
cd Runner
./run-test.sh TraceNoC-TPDM-Trace-Capture
```

The log lists every route as `tpdmN(<DT node>) traceNocN`. To exercise a
known route, name its TPDM by CoreSight device or, more stably across
kernels, by DT node. In LAVA, set the `TPDM` parameter.

```sh
cd Runner/suites/Kernel/DEBUG/TraceNoC-TPDM-Trace-Capture
./run.sh --tpdm tpdm23
./run.sh --tpdm tpdm@111a6000
```

## Prerequisites

- `CONFIG_CORESIGHT_TNOC` (`m` in `qcom.config`), CoreSight TPDM and TMC.
- A SoC whose device tree describes a TraceNoC, for example Kaanapali.

## Results

- `PASS`: every TraceNoC node is registered and TPDM data crossed one
  TraceNoC with the expected trace ID.
- `FAIL`: a TraceNoC node is not registered, the route did not deliver the
  test data volume over the control run for its trace ID, its capture
  failed, or `--tpdm` names no TPDM that feeds a TraceNoC.
- `SKIP`: the device tree has no TraceNoC, no TPDM feeds a TraceNoC, no
  readable sink is reachable, or other tracing is using every route. The
  registration checks alone never give `PASS`.

Raw captures and decoded trace IDs are kept under
`results/TraceNoC-TPDM-Trace-Capture/`.
