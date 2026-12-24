Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# ETR SMMU Trace Stability

Repeats CoreSight trace captures through every TMC-ETR whose DMA is
translated by an SMMU, for a bounded number of captures or seconds, so that
the ETR driver allocates, maps and frees its trace buffer many times.

The test builds a rotation of every ETR with `iommus` in the device tree,
each buffer mode it offers among `flat` and `tmc-sg`, and each size in
`--buffer-sizes`. Changing the mode or the size makes the driver allocate a
new DMA buffer and free the previous one. Each capture:

1. sets the ETR's `buf_mode_preferred` and `buffer_size`;
2. captures a pinned CPU workload from a CPU trace source routed to that ETR
   with the shared `coresight_capture`;
3. checks that the read data holds the source's trace ID with an alignment
   synchronization packet, is no larger than the buffer, and that the ETR
   reads disabled afterwards.

The run stops at the first failing capture and reports it. File handles,
slab, kernel-held memory and tasks are checked every `--health-every` captures.

At the end every ETR is read once with its sink disabled, which makes the
driver free the buffer it keeps for reading, the original buffer settings are
restored, and the test checks that:

- MemAvailable did not drop by more than `--max-mem-drop-kb`, so the DMA
  buffers were released;
- file handles, slab, kernel-held memory and tasks did not grow beyond the limits;
- the SMMU reported no context fault for any ETR stream ID;
- the kernel log has no CoreSight fault blocks or device errors, except the TMC
  ready timeout described below.

When the device tree has a TMC control unit (CTCU) that is not registered,
the test loads `coresight_ctcu` for the run, as ETR-SMMU-Trace-Capture does,
and unloads it afterwards. ETR-SMMU-Trace-Capture reports the missing
automatic load.

## cpuidle and the TMC ready timeout

Every online CPU, not only the traced ones, is held out of its cpuidle states
deeper than WFI for the whole run with `cpuidle_hold_shallow_online`. The
states held and restored are printed per CPU (`[cpuidle-held]`,
`[cpuidle-restored]`), and they are restored on every exit path, the EXIT
trap included. On CPU PM entry, `coresight_pm_save()` disables the trace path
up to the sink, ETF links included, from the idle task. The CoreSight
maintainers asked for the test to run with cpuidle disabled
(qualcomm-linux/kernel#1726).

With cpuidle held, `tmc_etfN: timeout while waiting for TMC to be Ready` is
the known effect of very high ETM/ETE trace throughput on the upstream
100 µs TMCReady poll (kernel#1726). Each timeout is matched to the capture
whose window contains its kernel timestamp:

- When every capture it hit passed the same integrity checks as the others,
  and read at least 75% of the bytes of the smallest timeout-free capture of
  the same sink and settings, the test logs `known high-throughput TMC ready
  timeout (kernel#1726)` as a WARN, with the capture throughput in bytes/s.
- When such a capture lost or corrupted trace data, the test FAILs.
- Any other CoreSight kernel error FAILs.

The matching is saved in `capture-windows.tsv` and `tmc-ready-verdict.txt`.

## Prerequisites

- A debug build with CoreSight (meta-qcom `DEBUG_BUILD=1`), a TMC-ETR with
  `iommus` and a CPU trace source routed to it, and root.
- Without a CoreSight bus the test SKIPs only when the live device tree has
  no enabled `arm,coresight-*` node, and FAILs when the kernel did not
  register the CoreSight nodes the device tree has.

## Usage

```sh
cd Runner/suites/Kernel/DEBUG/ETR-SMMU-Trace-Stability
./run.sh --duration 120
./run.sh --iterations 400 --duration 0 --buffer-sizes 0x10000,0x100000
```

| Option | Default | Meaning |
|---|---|---|
| `--iterations N` | 0 (no limit) | Captures to run |
| `--duration S` | 120 | Seconds to run, the first limit reached stops the run |
| `--buffer-sizes LIST` | 0x10000,0x20000 | ETR buffer sizes to rotate (YAML `ETR_BUFFER_SIZES`) |
| `--health-every N` | 10 | Captures between resource checks |
| `--max-mem-drop-kb N` | 65536 | Allowed MemAvailable drop after the buffers are released |
| `--max-file-growth N`, `--max-task-growth N`, `--max-slab-growth-kb N`, `--max-kernel-growth-kb N` | 256, 32, 16384, 65536 | Allowed resource growth |

Evidence is written under `results/ETR-SMMU-Trace-Stability/`: the rotation
plan, `iterations.tsv`, the failing capture's directory, SMMU fault lines per
ETR and the kernel log window.
