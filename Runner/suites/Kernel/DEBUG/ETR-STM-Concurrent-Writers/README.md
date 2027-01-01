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

`--writers` dd processes write to one open of `/dev/<stm>` at the same time,
so they share one STM master/channel; the parent holds the open until every
writer has exited. Their total exceeds the buffer size by `--overshoot`. Every writer must
exit 0 within 180 s, the ETR read must be exactly the buffer size, carry the
STM trace ID, and the kernel log must hold no SMMU context fault for the ETR
stream IDs and no CoreSight fault. A buffer allocated in another mode than
the requested one (read from the dynamic debug message) is a FAIL, and so
is a case with no allocation line while dynamic debug is on.

Limitation: one priming write assigns the STM master/channel before the
writers start. The first write on a shared open races in `stm_output_assign()`
(unlocked `nr_chans` test in `stm_char_write()`: a losing writer hits the
`WARN_ON_ONCE` and gets `-EINVAL`), so that race is deliberately not exercised.
It is tracked as https://github.com/qualcomm-linux/kernel/issues/1791.

Per-writer data cannot be told apart in the sink, so isolation is limited to
the writers' exit status and the integrity of the wrapped read.

## SKIP conditions

No CoreSight bus, STM, STP policy, ETR or route; not root; trace components
already active; requested modes not offered. An enabled `arm,coresight-stm` or `arm,coresight-tmc` node in the live
device tree that the kernel did not register is a FAIL, not a SKIP, printed
with the driver option state and the kernel's probe error; a kernel built
with `CONFIG_CORESIGHT_STM` or `CONFIG_CORESIGHT_LINK_AND_SINK_TMC` not set,
or absent from its config, is a SKIP. An ETR that another session holds
is a SKIP for that case, naming the owner: an enabled source of another
session reaches it (checked without opening the sink), a second read of
the stopped sink still returns data, another reader has it open, or
enabling the STM returns EBUSY (a perf session). The STM source this test
enabled that does not read back 0 after the write is a FAIL.
