Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# ETR-SMMU-Capture-Stability

Debug build only. Repeats the ETR-SMMU-Trace-Capture scenario `ITERATIONS`
times for every TMC-ETR whose DT node has `iommus`, in each of the `flat` and
`tmc-sg` buffer modes it offers.

```sh
./run.sh [--iterations N] [--buffer-size BYTES] [--kernel-growth-kb KB] [--decode-bytes BYTES] [--time-budget S]
```

Every iteration must capture decodable trace from the source: the oldest and
the newest `--decode-bytes` (default 0x40000, 0 decodes the whole capture) of
the read must both carry the source trace ID with an alignment
synchronization packet. A whole 4 MiB capture takes minutes to decode in
shell tools on some targets, so only these two windows are decoded. The run
stops starting captures once `--time-budget` seconds (default 840) could be
exceeded and records a FAIL naming the captures that ran, so a verdict is
always published inside the LAVA test timeout. Across the run
the suite checks that the ETR IOMMU group is unchanged, kernel-held memory
(`kernel_kb`, which excludes page cache and process memory) and slab did not
grow by more than `--kernel-growth-kb` (default 32768, four 4 MiB ETR buffers
per 32 MiB; chosen from the buffer size, not derived from LAVA samples, so set the option from board data) after the first
(warm-up) capture of each ETR mode (judged per mode, so the one-time flat or tmc-sg allocation is excluded), open files grew by at most 64, with the per-capture table
(MemAvailable is logged only, it moves with page cache and services) printed, the process count did not grow by more than 20,
no trace source or sink that was disabled at start is enabled at the end, and the kernel log has no SMMU
context fault for the ETR stream IDs or CoreSight fault. The kernel log is
saved per capture, and a capture whose window lost its start (the printk ring
buffer wrapped) is named as incomplete evidence. An iteration without
decodable trace fails the mode but the remaining iterations still run; each
one prints its capture log, size, duration, trace ID table and kernel log
window, and the FAIL names how many were invalid. ETR buffer mode and size are
restored on exit.

SKIP: no CoreSight bus, not root, no ETR, no ETR with `iommus`, tracing already
active, or no capture completed.
