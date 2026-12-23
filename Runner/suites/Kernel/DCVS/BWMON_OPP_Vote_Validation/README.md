# BWMON_OPP_Vote_Validation

Cross-checks the interconnect votes of every Qualcomm bandwidth monitor
(`drivers/soc/qcom/icc-bwmon.c`) against independent sources over an idle,
a memory load and a recovery window.

## Checks

1. Every vote of every monitor is an `opp-peak-kBps` of its device-tree OPP
   table; 0 or an off-table value fails.
2. Every monitor has request rows in `interconnect_summary`.
3. A monitor votes the same peak on every node of its path; a split seen in
   two consecutive snapshots fails, one seen once is a vote update in flight.
4. The number of vote changes does not exceed the monitor interrupt delta in
   `/proc/interrupts`, and every monitor has an interrupt line.
5. All monitors stay bound, and the kernel log has no interconnect or
   qcom-bwmon errors.

## Console output

The console log carries what is needed to debug a failure: the
`/proc/interrupts` line of every monitor at the start and end, the bw_mem
load result (per-run rates, aggregate and per-worker rate with its CPU) and,
for the idle, load and recovery windows, every monitor's sample count,
min/median/max vote and vote changes with their times.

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
./run.sh [--idle-seconds 3] [--load-seconds 6]
```

LAVA parameters: `IDLE_SECONDS`, `LOAD_SECONDS`.

## Results

Evidence (vote traces, snapshots, kernel log window) is kept under
`results/<suite>/run-*` next to `run.sh`. An image without BWMON nodes, without
debugfs or without a load tool SKIPs with the missing piece named; a BWMON node
that is not bound, or any failed assertion, FAILs with the device and values.
