Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# CoreSight Trace Throughput KPI

Measures CoreSight trace capture KPIs for one CPU trace source (ETE or
ETMv4, the lowest schedulable CPU's by default) and reports median, minimum
and maximum per metric.

## Capture throughput (every reachable ETF and ETR)

For each sysfs-readable sink the source reaches, the shared
`coresight_multi_capture` holds the CPU out of power-down idle, enables the
sink and the source, runs a finite workload of `--workload` shell
iterations pinned to the CPU and reads the sink. ETR buffers are set to
`--buffer-size` and restored afterwards.

- A capture that fills the sink buffer holds only the buffer capacity, so
  the workload is reduced to a quarter and the sink is measured again from
  the warm-up, down to 100 iterations.
- After `--warmup` captures, `--samples` captures are measured. Each must
  hold data for the source's trace ID with an alignment synchronization
  packet in its first 64 KiB, or else its first MiB.
- A sink whose buffer still fills at 100 iterations, always or in some
  captures (a small ETF, or an ETR on a fast CPU), is measured as a lower
  bound instead: a full sample must hold data for the source's trace ID in
  its newest MiB, and `throughput-lower-bound` (KiB/s) is the capacity
  divided by the workload window. A sample that does not fill the buffer
  measures the throughput exactly and counts as a lower bound too. The
  samples measured before the first full capture are kept.
- Metrics: `capture-bytes` (bytes) and `throughput` (KiB/s), the bytes
  divided by the workload window. The window includes starting the pinned
  workload, so short workloads under-report the trace rate.

## ETR fill time (every reachable ETR)

`coresight_sink_fill_time` starts the source with a pinned workload that
runs until the buffer is full and polls the TMC status register
(`mgmt/sts`, Full bit) for up to `--fill-timeout` seconds. The ETR buffer is
`--fill-buffer-size`, or 0x400000 or 0x100000 when the ETR cannot allocate
it or the measured throughput would not fill it in half of the timeout. One
warm-up and `--fill-samples` samples are taken. Each sample's trace content
is verified and the retained ETR buffer is freed afterwards.

- Metrics: `fill-time-<size>` (ms) and `fill-rate` (KiB/s).
- An ETR that never reports Full within the timeout is logged and only fails
  with `--max-fill-ms`.

Each sample is timed with `date +%s%N` and cross-checked against
`/proc/uptime`. A sample whose wall clock stepped is discarded. Fewer than
3 valid samples for a metric FAILs. The kernel log must have no CoreSight
fault blocks or device errors, except the TMC ready timeout described
below.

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

- A debug build with CoreSight (meta-qcom `DEBUG_BUILD=1`), a CPU trace
  source with a path to a TMC sink, and root.
- Without a CoreSight bus the test SKIPs only when the live device tree has
  no enabled `arm,coresight-*` node, and FAILs when the kernel did not
  register the CoreSight nodes the device tree has.

## Usage

```sh
cd Runner/suites/Kernel/DEBUG/CoreSight-Trace-Throughput-KPI
./run.sh
./run.sh --source ete2 --sinks tmc_etr0 --samples 20 --max-fill-ms 500
```

| Option | Default | Meaning |
|---|---|---|
| `--samples N` | 10 | Measured captures per sink, at least 3 |
| `--warmup N` | 2 | Unmeasured captures per sink first |
| `--source NAME` | lowest CPU's source | CPU trace source |
| `--sinks LIST` | every reachable sink | Comma-separated sinks to measure |
| `--workload N` | 200000 | Pinned workload iterations, reduced while it fills the buffer |
| `--buffer-size BYTES` | 0x1000000 | ETR buffer for the throughput captures |
| `--fill-buffer-size BYTES` | 0x1000000 | ETR buffer for the fill samples |
| `--fill-samples N` | 5 | Fill samples per ETR, 0 skips, else at least 3 |
| `--fill-timeout S` | 10 | Seconds to wait for Full |
| `--min-throughput-kbps N` | none | Optional goal on each sink's median throughput |
| `--max-fill-ms N` | none | Optional goal on each ETR's median fill time |

Evidence is written under `results/CoreSight-Trace-Throughput-KPI/`:
`kpi.tsv` (metric, unit, samples, median, min, max), `samples.tsv`,
`sinks.tsv` (capacity and the workload used), and per-sample directories
with the capture logs.

Related suites: ETE-Trace-Capture, etm_trace, ETR-SMMU-Trace-Capture,
CoreSight-Multi-Source-Trace-Concurrency.
