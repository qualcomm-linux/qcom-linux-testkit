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
5. The allocated buffer mode is read from the `coresight-tmc-etr.c` dynamic
   debug message when available. `buf_mode_preferred` is only tried first and
   the driver falls back to another mode silently, so a buffer allocated in
   another mode than the requested one is a FAIL. The driver reuses a held
   buffer of the same size without allocating and only a read frees it, so
   before each capture the test reads and frees a buffer another session
   left unread; every capture then allocates, and with dynamic debug on a
   case whose kernel log window has no allocation line is a FAIL too. Without
   dynamic debug the PASS line says the allocated mode was not verified.

Every case prints a line with the bytes written, the bytes read and the trace
IDs seen. Raw captures are kept under `results/ETR-STM-Buffer-Wrap/`. Changed
ETR settings, STM and sink enables, dynamic debug, the STP policy and a CTCU
module loaded by the test are restored on exit.

## SKIP conditions

No CoreSight bus, STM class device, STP policy support, ETR or STM-to-ETR
route; not root; trace components already active; requested modes not offered.
A failed STM or ETR operation is a FAIL. An enabled `arm,coresight-stm` or `arm,coresight-tmc` node in the live
device tree that the kernel did not register is a FAIL, not a SKIP, printed
with the driver option state and the kernel's probe error; a kernel built
with `CONFIG_CORESIGHT_STM` or `CONFIG_CORESIGHT_LINK_AND_SINK_TMC` not set,
or absent from its config, is a SKIP. An ETR that another session holds
is a SKIP for that case, naming the owner: an enabled source of another
session reaches it (checked without opening the sink), a second read of
the stopped sink still returns data, another reader has it open, or
enabling the STM returns EBUSY (a perf session). The STM source this test
enabled that does not read back 0 after the write is a FAIL.

## Not covered

Concurrency, KPI and long-duration levels are not part of this suite.
The KPI level (write and drain throughput in MB/s per buffer size and mode,
from the elapsed time of the `/dev/stm` write and the `/dev/tmc_etr` read) is
an open gap. The figures are bound by the userspace write and read path, so a
KPI suite would need a fixed workload, warm-up and median/min/max samples.
