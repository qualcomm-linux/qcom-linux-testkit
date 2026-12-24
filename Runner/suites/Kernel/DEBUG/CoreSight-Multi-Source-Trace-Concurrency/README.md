Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# CoreSight Multi-Source Trace Concurrency

Traces several CoreSight sources at the same time and checks that each
source's data arrives intact and attributable in the sink.

## Shared-sink scenario

1. The test lists the CPU trace sources (ETE or ETMv4) on schedulable CPUs
   and picks a sink reachable from at least two of them: an ETR first (the
   ETR DMA is behind the SMMU on most targets), else another readable sink.
   `--sink` selects one.
2. When an STM is present and reaches the sink, an STP policy is created in
   configfs (and `stm_p_basic` loaded when needed) so writes to its STM
   device are accepted.
3. `--cpu-sources` sources (two by default, spread from the lowest to the
   highest CPU so they sit in different clusters) and the STM are traced.
   The test shell and the STM writer are pinned to an online CPU that is not
   traced, so the controller's own activity does not flood a traced CPU.
   `coresight_multi_capture` enables the sink and every source, holding each
   traced CPU out of power-down idle, then starts at once one finite workload
   pinned to each CPU and, for the STM, `--stm-messages` 32-byte writes
   through one open file, then two writes with one open each. All
   workers are waited for, the sources disabled and the sink read.
4. A capture that filled the sink buffer has overwritten its oldest data, so
   it is repeated with a quarter of the workload, down to 500 iterations. A
   capture larger than 8 MiB is repeated the same way, because decoding it
   in the shell takes about half a minute per MiB on small cores. If the
   buffer still wraps or the capture is still larger than 8 MiB, only its
   newest 8 MiB are decoded, and the STM must carry data but cannot be held
   to the full byte count.

Checks:

- every enabled source reports a trace ID and no two sources share one;
- each CPU source's trace ID has data in the sink with an alignment
  synchronization packet;
- the STM trace ID carries at least the bytes written.

A source that has no trace in the concurrent capture is then captured alone
into the same sink and the result is logged, so the report shows whether the
source fails only under concurrency or on its own as well.

## Two-sink scenario

When enabling two sinks makes some CPU sources select one sink and others
the other (the driver picks the first activated sink on the path), one
source per sink is traced in parallel. Each source's data must arrive in its
own sink and none of it in the other. Topologies where every source reaches
the same sink first log the scenario as not applicable.

The kernel log must have no CoreSight fault blocks or device errors, except
the TMC ready timeout described below.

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

- A debug build with CoreSight (meta-qcom `DEBUG_BUILD=1`), at least two CPU
  trace sources with a path to a readable sink, and root.
- For the STM part: an STM with an STM class device and configfs
  (`CONFIG_STM_PROTO_BASIC`). Without them only CPU sources are traced.
- Without a CoreSight bus the test SKIPs only when the live device tree has
  no enabled `arm,coresight-*` node, and FAILs when the kernel did not
  register the CoreSight nodes the device tree has.

## Usage

```sh
cd Runner/suites/Kernel/DEBUG/CoreSight-Multi-Source-Trace-Concurrency
./run.sh
./run.sh --cpu-sources 2 --stm 0 --sink tmc_etf0
```

| Option | Default | Meaning |
|---|---|---|
| `--cpu-sources N\|all` | 2 | CPU sources enabled together, at least 2, spread across CPUs |
| `--stm 0\|1` | 1 | Also trace the STM with concurrent writes |
| `--sink NAME` | first ETR reachable | Shared sink |
| `--workload N` | 2000 | Loop iterations of each pinned CPU workload |
| `--stm-messages N` | 200 | 32-byte messages written to the STM |
| `--buffer-size BYTES` | 0x1000000 | ETR buffer size during the captures, restored afterwards |
| `--two-sinks 0\|1` | 1 | Also run the parallel two-sink capture when the topology allows |

Evidence is written under `results/CoreSight-Multi-Source-Trace-Concurrency/`:
per scenario `sources.txt` (source, trace ID, CPU), the raw sink captures,
`<sink>-ids.txt` (trace ID, bytes, sync packet seen) and the kernel log window.

Related suites: MultiSource-STM-ETM (sequential enables), etm_trace,
ETE-Trace-Capture, ETR-SMMU-Trace-Capture.
