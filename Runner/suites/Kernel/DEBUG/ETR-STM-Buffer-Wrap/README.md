Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# ETR-STM-Buffer-Wrap

Debug build validation (distro=debug) of TMC-ETR buffer wrap with the STM
source (`coresight-tmc-etr.c`, `coresight-stm.c`).

```sh
cd Runner/suites/Kernel/DEBUG/ETR-STM-Buffer-Wrap
./run.sh [--buffer-sizes LIST] [--modes LIST] [--iterations N] [--overshoot N] [--sink NAME]
cat ETR-STM-Buffer-Wrap.res
```

## Standalone usage

`run.sh` needs only root and the image's busybox or coreutils. It makes
`/dev/<stm>` writable through a temporary STP policy and removes it on exit.
LAVA YAML params map to the options with the same defaults: `BUFFER_SIZES`
(`0x10000,0x100000,0x400000`), `MODES` (`flat,tmc-sg`), `ITERATIONS` (1),
`OVERSHOOT` (2), `SINK` (all reachable ETRs).

## What is checked

For every TMC-ETR the STM reaches, every requested buffer mode the ETR offers
and every buffer size, repeated `--iterations` times:

1. `buf_mode_preferred` and `buffer_size` are set and read back.
2. The ETR sink and the STM source are enabled, `overshoot` times the buffer
   size is written through one open of `/dev/<stm>`, the STM is stopped and
   `/dev/<etr>` is read.
3. The read must be exactly the buffer size (the ring wrapped) and its
   formatter frames must carry data for the STM trace ID (`mgmt/trctraceid`).
4. When the ETR has `iommus`, the kernel log window must hold no SMMU context
   fault for its stream IDs, and no CoreSight fault or device error.
5. The allocated buffer mode is read through dynamic debug when available. If
   the driver fell back to another mode, that case is a SKIP (the mode was not
   exercised) rather than a PASS.

Every case prints a line with the bytes written, the bytes read and the trace
IDs seen. Raw captures are kept under `results/ETR-STM-Buffer-Wrap/`. Changed
ETR settings, STM and sink enables, dynamic debug, the STP policy and a CTCU
module loaded by the test are restored on exit.

## SKIP conditions

No CoreSight bus, STM class device, STP policy support, ETR or STM-to-ETR
route; not root; trace components already active; requested modes not offered.
A failed STM or ETR operation is a FAIL.

## Not covered

Concurrency, KPI and long-duration levels are not part of this suite.
The KPI level (write and drain throughput in MB/s per buffer size and mode,
from the elapsed time of the `/dev/stm` write and the `/dev/tmc_etr` read) is
an open gap. The figures are bound by the userspace write and read path, so a
KPI suite would need a fixed workload, warm-up and median/min/max samples.
