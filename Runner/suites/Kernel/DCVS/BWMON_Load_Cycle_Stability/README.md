# BWMON_Load_Cycle_Stability

Repeats memory load on and off cycles until `--iterations` or
`--duration`, whichever comes first.

## Checks

1. In every iteration every monitor raises its median vote under load above
   the higher of the median of its idle window (the previous recovery window,
   for the first iteration the last baseline window) and the settled idle
   vote, and returns to its settled idle
   vote after the load, with OPP-table votes only. The settled idle vote is
   the lower median of the medians of three `--idle-seconds` idle windows
   sampled before the first load (`idle-medians.txt`, logged as `[BWMON-
   IDLE]`), so a vote held into a minority of those windows cannot define it,
   and a recovery window never raises it. The baseline and recovery windows
   are traced continuously, not every 500 ms, because an idle vote may toggle
   between its two lowest OPPs every few tens of ms. The idle maximum is no
   reference for the rise: a recovery window starts with the loaded vote for
   the few ms the driver needs to vote down, so a load that saturates the top
   OPP cannot exceed it; a load median at the top OPP counts as raised
   whenever that reference is below it. A recovery whose minimum
   stays above the settled idle vote FAILs; the FAIL says whether the vote
   stopped changing for at least the last 10 samples and 1 s of the window,
   also after a partial fall, the zero-traffic hold of kernel#1732, was
   still changing above it at the end, or had too few samples to tell. An LLCC monitor (`qcom,*-llcc-bwmon`), which
   counts every DDR master, may return to an ambient level instead when its
   recovery median is below its loaded median; that is logged. The first
   failing iteration is reported and ends the run; `iterations.tsv` holds
   every iteration.
2. Every `--health-every` iterations all monitors are still bound and a
   resource snapshot is taken.
3. Across the run the monitor interrupt count grows and the kernel log
   stays clean. From the first health check, past warm-up, to the end, file
   handles (+256), tasks (+32) and unreclaimable slab (SUnreclaim,
   +8192 kB) do not grow; total slab is logged only. Kernel-held memory
   (`kernel_kb`) and SUnreclaim are sampled after every iteration
   (`resources.log`) and FAIL when both the median and the trimmed mean of
   their per-iteration increments, scaled over those iterations, exceed
   +32768 kB for `kernel_kb` or +4096 kB for SUnreclaim. A single low or
   high snapshot changes at most two increments, one up and one down, and
   raises neither statistic.

A monitor whose idle median is at its top OPP in every iteration SKIPs its
rise and fall check.

## Console output

The console log carries what is needed to debug a failure: every monitor's
idle-window medians and settled idle vote, one line per iteration with every
monitor's idle median/idle max/load median/recovery min/settled idle vote
and result and the bw_mem load, and for the first failing iteration the full
vote changes of its windows and the per-worker rates.

## Requirements

- Enabled `qcom,*-cpu-bwmon`, `qcom,*-llcc-bwmon`, `qcom,msm8998-bwmon` or
  `qcom,sdm845-bwmon` nodes bound to the upstream `qcom-bwmon` driver
  (`CONFIG_QCOM_ICC_BWMON`).
- debugfs mounted on `/sys/kernel/debug` (`CONFIG_DEBUG_FS`,
  `CONFIG_INTERCONNECT`) for `interconnect/interconnect_summary`.
- A memory load tool from the image: lmbench `bw_mem`, else `dd`. One worker
  is pinned to every online CPU with `taskset` when it is present.
- Root.

## Usage

```sh
./run.sh [--iterations 0] [--duration 180] [--load-seconds 3] \
         [--idle-seconds 3] [--health-every 10]
```

LAVA parameters: `ITERATIONS`, `DURATION`, `LOAD_SECONDS`,
`IDLE_SECONDS`, `HEALTH_EVERY`.

## Results

Evidence (vote traces, snapshots, kernel log window) is kept under
`results/<suite>/run-*` next to `run.sh`. An image without BWMON nodes, without
debugfs or without a load tool SKIPs with the missing piece named; a BWMON node
that is not bound, or any failed assertion, FAILs with the device and values.
