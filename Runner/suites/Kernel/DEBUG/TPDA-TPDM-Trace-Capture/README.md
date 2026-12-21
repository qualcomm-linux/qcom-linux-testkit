Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# TPDA TPDM Trace Capture

Checks that TPDM data aggregated by a TPDA reaches the trace sinks.

1. Every enabled `qcom,coresight-tpda` device-tree node must register a
   CoreSight device. When none is registered and the driver is built as a
   module, `coresight-tpda` is loaded first and unloaded at the end. On SoCs
   whose ETRs sit behind a TMC control unit (CTCU), `coresight_ctcu` is
   loaded the same way, since the CTCU filters the trace IDs an ETR accepts.
2. Routes are TPDMs with an `integration_test` control whose output port
   feeds a TPDA input. Only the first route whose TPDA reaches a readable
   sink is exercised, or the one `--tpdm` names, because enabling TPDMs
   route after route has reset some SoCs.
3. For every readable sink the TPDA reaches, a control capture enables the
   route without test writes. Then a capture with integration_test value 1
   (64-bit transfers) runs, followed by value 2 (32-bit) when value 1
   delivers nothing. A TPDA does not export its trace ID, so the test data
   is the one trace ID that grew by at least the integration-test volume
   over the control. Every sink must carry it under the same ID.
4. `--iterations` captures through the first sink must each deliver the
   test data under that ID.
5. The TPDM must be released afterwards. File handles, slab, kernel memory
   and tasks must not grow beyond the limits, and the kernel log must have no
   CoreSight faults. The `timeout while waiting for TMC to be Ready` message
   of an ETF is qualcomm-linux/kernel#1726 and is reported as a warning.

Some TPDMs have a known integration_test hardware issue
(qualcomm-linux/kernel#1699). Choose another route with `--tpdm`. Routes
through a TraceNoC are covered by TraceNoC-TPDM-Trace-Capture.

## Prerequisites

- A debug build with CoreSight TPDM and TPDA drivers (meta-qcom
  `DEBUG_BUILD=1`), validated on `distro=debug` images, and root.

## Usage

```sh
./run.sh
./run.sh --tpdm tpdm@4003000 --iterations 20
```

| Option | Default | Meaning |
|---|---|---|
| `--tpdm NAME` | first route with a readable sink | TPDM device or DT node name |
| `--iterations N` | 5 | Test captures through the first sink |
| `--max-file-growth N` | 256 | Allowed file handle growth |
| `--max-slab-growth-kb N` | 16384 | Allowed unreclaimable slab growth |
| `--max-kernel-growth-kb N` | 65536 | Allowed kernel memory growth |
| `--max-task-growth N` | 32 | Allowed task count growth |

The YAML parameters `TPDM` and `ITERATIONS` map to these options. Evidence
is kept under `results/TPDA-TPDM-Trace-Capture/`.
