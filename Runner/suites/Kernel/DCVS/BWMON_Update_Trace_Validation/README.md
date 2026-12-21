# BWMON_Update_Trace_Validation

Validates the voting decisions of every Qualcomm bandwidth monitor from its
`icc_bwmon:qcom_bwmon_update` trace events, recorded in a private tracefs
instance over an idle, a memory load and a recovery window.

## Checks

1. Every event names a bound monitor.
2. For each event, `up_kbps` is the smallest OPP at or above `meas_kbps`
   (the largest OPP when the measurement exceeds the table) plus one, and
   `down_kbps` is the next lower OPP, or the target itself at the lowest
   OPP, as `bwmon_intr_thread()` computes them from the device-tree table.
3. Every monitor reports at least one event (a ring-buffer overrun SKIPs
   instead).
4. The kernel log has no interconnect or qcom-bwmon errors.

## Console output

The console log carries what is needed to debug a failure: the
`/proc/interrupts` lines, the bw_mem load result and, for the idle, load and
recovery phases (marked in the trace with `trace_marker`), every monitor's
event count, min/median/max `meas_kbps` and the last measured/up/down
values. The first inconsistent events are printed with the expected
thresholds.

## Requirements

- Enabled `qcom,*-cpu-bwmon`, `qcom,*-llcc-bwmon`, `qcom,msm8998-bwmon` or
  `qcom,sdm845-bwmon` nodes bound to the upstream `qcom-bwmon` driver
  (`CONFIG_QCOM_ICC_BWMON`).
- debugfs mounted on `/sys/kernel/debug` (`CONFIG_DEBUG_FS`,
  `CONFIG_INTERCONNECT`) for `interconnect/interconnect_summary`.
- A memory load tool from the image: lmbench `bw_mem`, else `dd`. One worker
  is pinned to every online CPU with `taskset` when it is present.
- Root.
- tracefs (`CONFIG_TRACING`) with instance support; the event is part of
  `CONFIG_QCOM_ICC_BWMON`. Missing tracefs or a missing event SKIPs.

## Usage

```sh
./run.sh [--idle-seconds 2] [--load-seconds 5]
```

LAVA parameters: `IDLE_SECONDS`, `LOAD_SECONDS`.

## Results

Evidence (vote traces, snapshots, kernel log window) is kept under
`results/<suite>/run-*` next to `run.sh`. An image without BWMON nodes, without
debugfs or without a load tool SKIPs with the missing piece named; a BWMON node
that is not bound, or any failed assertion, FAILs with the device and values.
