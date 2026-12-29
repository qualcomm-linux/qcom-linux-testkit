# BWMON_CPU_Hotplug_Vote_Validation

Checks that bandwidth monitor votes are not left high when CPUs go offline
under load (the "bus votes when the big CPUs are hotplugged" case).

## Sequence

1. Trace three 2 s idle windows, then start a memory load on every CPU.
   The settled idle vote of a monitor is the lower median of the three
   window medians (logged as `[BWMON-IDLE]`), so a vote held into one of
   them cannot define it. These windows and the window after the load are
   traced continuously, not every 500 ms, because an idle vote may toggle
   between its two lowest OPPs every few tens of ms.
2. Take every CPU of the last cluster (the cluster of the highest-numbered
   online CPU, never CPU0) offline while the load runs.
3. Stop the load. Within `--fall-seconds` every monitor whose median vote
   rose above the higher of the last idle window's median and the settled
   idle vote must return to its settled
   idle vote with that cluster still offline; a monitor that stays above it
   FAILs. The FAIL says whether its vote stopped changing for at least the
   last 10 samples and 1 s of the window, also after a partial fall, the
   zero-traffic hold of kernel#1732, was still changing above it at the
   end, or had too few samples to tell. An LLCC
   monitor (`qcom,*-llcc-bwmon`), which counts every DDR master, passes when
   its median left the loaded level, as the ambient traffic of the other
   masters. A monitor that never rose SKIPs this check.
4. Bring the cluster back online and load again: every monitor's median vote
   must rise above its idle median; a load median at the top OPP counts as
   raised.
5. The kernel log has no interconnect, qcom-bwmon or CPU hotplug faults.
   The offlined CPUs are restored in cleanup.

## Console output

The console log carries what is needed to debug a failure: the bw_mem load
result before and after the hotplug, every monitor's idle-window medians and
settled idle vote, and, for every window (idle-1, idle-2, idle, load,
offline-load, offline-idle, back-idle, back-load), every monitor's sample
count, min/median/max vote and vote changes, plus the `/proc/interrupts`
lines.

## Requirements

- Enabled `qcom,*-cpu-bwmon`, `qcom,*-llcc-bwmon`, `qcom,msm8998-bwmon` or
  `qcom,sdm845-bwmon` nodes bound to the upstream `qcom-bwmon` driver
  (`CONFIG_QCOM_ICC_BWMON`).
- debugfs mounted on `/sys/kernel/debug` (`CONFIG_DEBUG_FS`,
  `CONFIG_INTERCONNECT`) for `interconnect/interconnect_summary`.
- A memory load tool from the image: lmbench `bw_mem`, else `dd`. One worker
  is pinned to every online CPU with `taskset` when it is present.
- Root.
- CPU hotplug (`CONFIG_HOTPLUG_CPU`) with a writable `online` file for
  every CPU of the target cluster, and more than one online CPU, else SKIP.

## Usage

```sh
./run.sh [--load-seconds 5] [--fall-seconds 4]
```

LAVA parameters: `LOAD_SECONDS`, `FALL_SECONDS`.

## Results

Evidence (vote traces, snapshots, kernel log window) is kept under
`results/<suite>/run-*` next to `run.sh`. An image without BWMON nodes, without
debugfs or without a load tool SKIPs with the missing piece named; a BWMON node
that is not bound, or any failed assertion, FAILs with the device and values.
