# BWMON_Concurrent_Voter_Validation

Runs several interconnect voters and readers at once: memory load workers
pinned to every CPU of every cluster, CPUFreq limit churn (which moves the
CPU OPP bandwidth votes of `qcom-cpufreq-hw`) and parallel readers of
`interconnect_summary`.

## Checks

1. Every memory load worker completes.
2. Every reader exits cleanly, at least `--readers` snapshots are taken in
   total, and no node shows a peak below its largest request peak, or an
   average below the sum of its request averages (the aggregation `icc-rpmh`
   and `icc-rpm` providers implement), in two consecutive snapshots of a
   reader. `icc_set_bw()` updates votes under `icc_bw_lock` while
   `interconnect_summary` is printed under `icc_lock`, so a mismatch seen in
   one snapshot only is a vote update in flight; those are counted and
   logged, not failed.
3. The CPUFreq churn toggled the limits at least once and ended with the
   limits restored.
4. Every monitor raises its median vote above its idle median (SKIP when the
   idle median is at its top OPP), so one sample above idle does not count;
   a load median at the top OPP counts as raised. The idle maximum is no
   reference, a transient of another master can reach the top OPP. A monitor that does not
   is loaded once more alone: if its median rises then, the
   contended load did not reach its next OPP threshold and the check SKIPs
   with both values; if it does not rise even alone, the check FAILs.
5. File handles (+256), tasks (+64) and unreclaimable slab (SUnreclaim,
   +8192 kB) do not grow across the window, all monitors stay bound and the
   kernel log stays clean. Total slab and kernel-held memory move by tens of
   MB between two snapshots with page cache and per-CPU lists, so they are
   logged only.

## Console output

The console log carries what is needed to debug a failure: the bw_mem load
result, every monitor's votes in the idle, concurrent and control windows
(sample count, min/median/max, changes), the snapshot count of every reader
with the first single-snapshot tears and confirmed violations, and the
`/proc/interrupts` lines.

## Requirements

- Enabled `qcom,*-cpu-bwmon`, `qcom,*-llcc-bwmon`, `qcom,msm8998-bwmon` or
  `qcom,sdm845-bwmon` nodes bound to the upstream `qcom-bwmon` driver
  (`CONFIG_QCOM_ICC_BWMON`).
- debugfs mounted on `/sys/kernel/debug` (`CONFIG_DEBUG_FS`,
  `CONFIG_INTERCONNECT`) for `interconnect/interconnect_summary`.
- A memory load tool from the image: lmbench `bw_mem`, else `dd`. One worker
  is pinned to every online CPU with `taskset` when it is present.
- Root.
- Writable CPUFreq `scaling_max_freq` for the churn, else the churn is
  skipped and the rest still runs; `--cpufreq-churn 0` disables it.

## Usage

```sh
./run.sh [--duration 20] [--readers 4] [--cpufreq-churn 1] [--churn-period-ms 200]
```

LAVA parameters: `DURATION`, `READERS`, `CPUFREQ_CHURN`,
`CHURN_PERIOD_MS`.

## Results

Evidence (vote traces, snapshots, kernel log window) is kept under
`results/<suite>/run-*` next to `run.sh`. An image without BWMON nodes, without
debugfs or without a load tool SKIPs with the missing piece named; a BWMON node
that is not bound, or any failed assertion, FAILs with the device and values.
