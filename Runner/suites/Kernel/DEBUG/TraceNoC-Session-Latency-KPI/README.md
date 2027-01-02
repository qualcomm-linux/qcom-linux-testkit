Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# TraceNoC Session Latency KPI

Measures how long the kernel takes to start and stop a trace session on one
TPDM to TraceNoC route from sysfs. Like the other TraceNoC suites, it is
validated on the debug build (meta-qcom `DEBUG_BUILD=1`, LAVA `distro=debug`).

The test finds the TPDMs that feed a registered TraceNoC (loading
`coresight-tnoc` when needed) and uses the first one with a readable sink
downstream, or the one named by `--tpdm`. A session is four writes:

1. `enable_sink=1` on the sink;
2. `enable_source=1` on the TPDM, where the kernel builds the path and enables
   every component on it, the TraceNoC included;
3. `enable_source=0`;
4. `enable_sink=0`.

The writes and the state reads are shell builtins. Each sample runs `--batch`
sessions between two clock reads (`get_clock_ns`, nanoseconds from `date`), so
the cost of one clock read, which is board dependent and printed with the
result, is spread over the batch. The cost of one clock read is measured in the
same sample and subtracted. The KPI is the session time, start plus stop, per
sample. One more session per sample is timed write by write and printed as an
informational breakdown; a single write is of the same order as the clock-read
jitter, so the breakdown is dominated by that jitter and is not judged.

The wall clock is settled once before the first sample (`ensure_reasonable_clock`,
`wait_for_time_sync`). A sample whose length differs between `get_clock_ns`
and `/proc/uptime` by more than 50 ms plus two clock reads, or with an interval
that runs backwards, is discarded and repeated (the wall clock stepped). A
sample whose batch took less than one clock read is discarded too: the
clock-read jitter exceeds the batch, so raise `--batch`. More than 5 discarded
samples are a FAIL that names the cause that discarded most of them.

Every session must read the source enabled after `enable_source=1`, the source
disabled after `enable_source=0` and the sink disabled after `enable_sink=0`.
A rejected write, a wrong state, or a CoreSight error in the kernel log during
the run is a FAIL, and so is a source or sink that still reads enabled after
the exit cleanup. The samples (ns) and the median, minimum and maximum (us) are
printed on the console.

This suite does not check trace data; TraceNoC-TPDM-Trace-Capture and
TraceNoC-TPDM-Trace-Stability do.

## Image applicability

The suite is validated on the debug build. As a note, the TraceNoC driver is
built from `qcom.config`, which every image's kernel merges (meta-qcom
`recipes-kernel/linux/linux-qcom-next_git.bb`, meta-qcom-distro
`recipes-products/images`), so the suite also runs on the other images; those
runs are not its validation:

| Image | Kernel build | Options | Driver built |
|---|---|---|---|
| base (`qcom-multimedia-image`) | `defconfig` + `hardening.config` + `prune.config` + `qcom.config` | `CONFIG_CORESIGHT=m`, `CONFIG_CORESIGHT_LINK_AND_SINK_TMC=m` (defconfig); `CONFIG_CORESIGHT_TNOC=m`, `CONFIG_CORESIGHT_TPDM=m` (selects `CORESIGHT_TPDA`) (qcom.config) | yes |
| overlay (`qcom-multimedia-proprietary-image`, `require qcom-multimedia-image.bb`) | same kernel as base | same | yes |
| debug (`DEBUG_BUILD`) | base fragments + `kernel/configs/debug.config` + `arch/arm64/configs/qcom_debug.config` | same | yes |
| RT (`linux-qcom-next-rt_git.bb`: `require linux-qcom-next_git.bb` + `rt.config`) | base fragments + `CONFIG_PREEMPT_RT=y` | same | yes |

A board whose devicetree has no enabled `qcom,coresight-tnoc` or
`qcom,coresight-itnoc` node SKIPs (hardware absent).

## Prerequisites

- A debug build with CoreSight (meta-qcom `DEBUG_BUILD=1`), an enabled `qcom,coresight-tnoc` or
  `qcom,coresight-itnoc` node fed by a TPDM, a readable sink downstream, root,
  and a `date` that prints nanoseconds.

## Usage

```sh
cd Runner/suites/Kernel/DEBUG/TraceNoC-Session-Latency-KPI
./run.sh [--samples N] [--warmup N] [--batch N] [--tpdm NAME] [--max-cycle-us US]
cat TraceNoC-Session-Latency-KPI.res
```

| Option | YAML | Default | Meaning |
|---|---|---|---|
| `--samples N` | `SAMPLES` | 10 | Measured samples |
| `--warmup N` | `WARMUP` | 1 | Samples run first and not counted (they absorb first-enable costs on the path, such as the sink buffer allocated when the source first enables it) |
| `--batch N` | `BATCH` | 10 | Sessions per sample, at most 100 |
| `--tpdm NAME` | `TPDM` | first route with a sink | TPDM by CoreSight device or DT node name |
| `--max-cycle-us US` | `MAX_CYCLE_US` | none | Optional goal for the median session time |

No goal is set by default: no cross-board data exists yet.

SKIP: no enabled TraceNoC node, no TPDM feeding a TraceNoC, no readable sink,
the route already in use by other tracing, or a `date` without nanoseconds.
Evidence: `results/TraceNoC-Session-Latency-KPI/`.
