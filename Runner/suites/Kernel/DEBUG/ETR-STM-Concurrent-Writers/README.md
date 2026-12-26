Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# ETR-STM-Concurrent-Writers

Debug build validation (distro=debug) of overlapping STM writers feeding one
TMC-ETR, in flat and scatter-gather buffer modes.

```sh
cd Runner/suites/Kernel/DEBUG/ETR-STM-Concurrent-Writers
./run.sh [--buffer-sizes LIST] [--modes LIST] [--writers N] [--iterations N] [--overshoot N] [--sink NAME]
cat ETR-STM-Concurrent-Writers.res
```

## Standalone usage

Run as root on the target without LAVA. YAML params map to the options with the
same defaults: `BUFFER_SIZES` (`0x100000,0x400000`), `MODES` (`flat,tmc-sg`),
`WRITERS` (4), `ITERATIONS` (1), `OVERSHOOT` (2), `SINK`.

## What is checked

`--writers` dd processes write to one open of `/dev/<stm>` at the same time
(closing the device drops the sysfs enable of the STM, so the parent keeps it
open). Their total exceeds the buffer size by `--overshoot`. Every writer must
exit 0 within 180 s, the ETR read must be exactly the buffer size, carry the
STM trace ID, and the kernel log must hold no SMMU context fault for the ETR
stream IDs and no CoreSight fault. A mode fallback makes that case a SKIP.

Per-writer data cannot be told apart in the sink, so isolation is limited to
the writers' exit status and the integrity of the wrapped read.

## SKIP conditions

No CoreSight bus, STM, STP policy, ETR or route; not root; trace components
already active; requested modes not offered.
