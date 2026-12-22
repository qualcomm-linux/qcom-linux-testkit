Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# ETR-SMMU-Trace-Capture

Validates that CoreSight TMC-ETR trace capture works behind the SMMU
(`drivers/hwtracing/coresight/coresight-tmc-etr.c`). An ETR writes trace to
system memory by DMA. When its device-tree node has `iommus`, that DMA goes
through SMMU translation, which also lets the driver use a large virtually
contiguous (flat) buffer.

```sh
cd Runner/suites/Kernel/DEBUG/ETR-SMMU-Trace-Capture
./run.sh [--buffer-size BYTES]
cat ETR-SMMU-Trace-Capture.res
```

For every ETR (a CoreSight device with `buf_modes_available`) whose DT node has
`iommus`:

- The TMC device must be in an IOMMU group with a translating `DMA` or `DMA-FQ`
  domain. A missing group, or an `identity` or `blocked` domain, fails.
- In each of the `flat` and `tmc-sg` buffer modes the ETR offers, the suite sets
  `buf_mode_preferred` and `buffer_size` (default `0x400000`, as the Axiom
  "config ETR memory buffer size from user space" case uses). It then captures
  a short CPU workload from an idle ETM/ETE through a route ending at that ETR.
  The trace read from `/dev/<etr>` is decoded from its CoreSight formatter
  frames, and the source's trace ID (`mgmt/trctraceid`) must carry data with
  an ETMv4/ETE alignment synchronization packet. A buffer holding only
  formatter padding or other trace IDs fails. Such a failure also logs the
  ETR's output connections, for example a TMC control unit (CTCU) that filters
  the trace IDs the ETR accepts, whether a CTCU is registered and the kernel's
  CoreSight messages during the test.
- `buf_mode_preferred` is only the first mode the driver tries: when that
  allocation fails it falls back to another mode silently. When dynamic debug
  is available (`/proc/dynamic_debug/control` or debugfs), the suite enables
  the `coresight-tmc-etr.c` messages for the run and reads the mode from
  `allocated buffer of size <n>KB in mode <m>`. A capture in another mode than
  the one requested fails. Without dynamic debug the result names only
  `buf_mode_preferred`. The dynamic debug state is restored on exit.
- When the device tree has a TMC control unit (`qcom,*-ctcu`), a registered
  CTCU is required. The CTCU filters the trace IDs each ETR accepts and its
  driver opens the filter for every enabled path, so without it the ETR
  receives no trace. An unregistered CTCU fails, and the suite then loads
  `coresight_ctcu` itself so the ETR captures are still exercised, unloading
  it again at the end.
- The kernel log during the test must have no arm-smmu context fault whose
  `cbfrsynra`/`SID` matches the ETR's DT stream ID, and no CoreSight warning,
  fault or device error such as a TMC flush or enable timeout. Faults from
  other stream IDs are only logged. The `timeout while waiting for TMC to be
  Ready` message of an ETF is qualcomm-linux/kernel#1726 and is reported
  as a warning. A failure replays the kernel's fault block to the console,
  so the LAVA log names the device and call path.

The original buffer mode and size are restored on exit, and every trace source
and sink the capture enabled is disabled again. The suite does not touch TPDM
or TraceNoC routes.

SKIP when there is no CoreSight bus, no ETR, no ETR with `iommus`, no idle CPU
trace source connected to an ETR, when another trace session is active, or
without root. When no ETR capture ran, the IOMMU group checks alone never give
`PASS`: the result is `SKIP`, or `FAIL` when a check failed. Evidence (capture logs, raw trace, IOMMU groups, stream IDs and
the kernel log window) is kept under `results/ETR-SMMU-Trace-Capture/` in the
current directory.
