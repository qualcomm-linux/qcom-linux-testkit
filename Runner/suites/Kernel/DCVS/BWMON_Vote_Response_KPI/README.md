# BWMON_Vote_Response_KPI

Measures how fast every Qualcomm bandwidth monitor moves its interconnect
vote under a real memory bandwidth load on every CPU.

## Measurement

Per cycle the votes are traced from `interconnect_summary` as fast as the
shell allows:

- **Settled idle vote:** the level most idle windows of the run sit at, the
  lower median of the idle-window medians of a monitor. A vote the driver
  held into a minority of the idle windows cannot define it.
- **Rise:** the median vote under load must be above the higher of the
  idle median of that cycle and the settled idle vote. The idle maximum is no reference for the verdict: a transient
  of another master can reach any OPP, and a load that saturates the top OPP
  cannot exceed it. A load median at the top OPP counts as raised whenever
  that reference is below it; a reference at the top OPP is `top`. The
  rise time is the first sample above the idle maximum after the load start,
  or the first sample at the load median when that is not above it.
- **Fall:** the vote must reach the settled idle vote within `--fall-ms`
  after the load workers were reaped; the fall time is the first sample at
  or below it, counted from the stop request, so it includes the stop time,
  which is logged separately. A missed fall whose vote did not change for
  at least the last 10 samples and 1 s of the window (half the window for a
  `--fall-ms` below 2000), also after a partial fall, is a held vote: a monitor that gets no down interrupt (the
  zero-traffic hold of kernel#1732). That fails in any cycle. A missed fall
  whose vote was still changing at the end, or that has fewer samples, is a
  late fall. Its fall time is above its window W (stop time plus
  `--fall-ms`), and it enters the fall statistics as `>W`. More than 10% of
  late cycles (2 of the default 10) puts the 90th percentile fall time
  beyond the window: FAIL. A single late cycle in 10 is logged as a
  warning.
- **LLCC monitors only** (`qcom,*-llcc-bwmon`): they count every DDR master,
  so after the load they return to an ambient level that differs between idle
  windows. A missed fall is checked again against the highest idle median of
  the windows that followed a fall or whose vote kept following that traffic
  (no unchanged run of 10 samples over 1 s), so a vote held from before
  cannot widen the band. The log lists every window the band came from. A
  vote held unchanged to the end of the window is still a missed fall within
  the band when it is above the highest idle median of the windows that
  followed a fall; at or below it, it is that steady ambient level. CPU
  monitors get no such band.
- **Unsettled cycle:** an idle window whose median is above the settled idle
  vote (or the LLCC band) started from a held vote. The cycle still counts
  for the verdict, but its rise and fall times are left out of the
  statistics, and the log names it.

`kpi.tsv` holds one row per cycle and monitor with the idle median and
maximum, the vote the fall had to reach, the verdict (`ok`, `ambient`,
`top`, `no-rise`, `no-fall` for a held vote, `late`, `unsampled`), whether
the cycle was settled and the vote the rise edge had to reach;
`sat` means the monitor already sat at its top OPP when the load started and
`-` means the edge was not reached in its window; `>W` is a late fall.
The summary reports min, median and max per monitor (a `>` value is a lower
bound that includes a late fall), the median poll
period, which bounds the resolution of every time, and the load stop latency.
The driver samples every 4 ms; the cpu-bwmon votes up after one sample and
down after 16 samples, so the rise time is dominated by the load tool start
(buffer allocation) and the fall time by the stop latency plus tens of
milliseconds.

## Console output

Each cycle logs, without the evidence files:

- the bw_mem load: per-run rates, the aggregate of all workers, the rate of
  each worker with its CPU, the stop time and the PSI memory stall time;
- for the idle, load and after-stop windows, every monitor's sample count,
  its min/median/max vote and its vote changes as `<ms>:<old>-><new>`;
- after the last cycle, every monitor's settled idle vote and, per cycle,
  its verdict, rise and fall edge and whether the cycle was settled, with the
  after-stop min/median of every missed fall.

The start and end of the run log the `/proc/interrupts` line of every
monitor, showing which monitors share a line. When the
`icc_bwmon:qcom_bwmon_update` tracepoint exists, the run also logs the
bandwidth each monitor measured in every phase of every cycle, the
thresholds it was left with and, as `[BWMON-EDGE]`, the trace-clock time of
the first driver update that raised the target to the rise edge after
the load start and that brought it to the settled idle vote after the stop
request. A fall that
the driver made but `interconnect_summary` did not show points at the
interconnect request, not at the monitor.

The load stop ends the whole lmbench process tree. `bw_mem` forks its
benchmark processes, and they used to keep loading memory after their parent
was stopped. Every `bw_mem` start also calibrates its timer with CPU-only
loops, about half a second without memory traffic per run, unless `ENOUGH`,
`TIMING_O` and `LOOP_O` are set; the workers set them (the tool line shows
`ENOUGH=<us>`) so the monitors see a continuous load.

## Verdict

- Every cycle saturated: SKIP for that monitor.
- A missing rise or a held vote in any cycle, settled or not: FAIL.
- A late fall: a warning, FAIL when more than 10% of the cycles fell late.
- No fall time at all from a settled cycle: FAIL.
- A median above `--max-rise-ms` or `--max-fall-ms`, when given: FAIL. A
  fall median that is a late fall (`>W`) or missing is above the goal.

A monitor's FAIL line names every failure class at once: each missed rise
with its cycle, whether that cycle started from an unsettled idle vote, how
the vote behaved in the load window (held at a value, or still changing)
and, with the tracepoint, the number of driver updates in that window; each
held vote with its cycle and value; and the late falls.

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
./run.sh [--cycles 10] [--idle-ms 2000] [--rise-ms 3000] [--fall-ms 3000] \
         [--max-rise-ms N] [--max-fall-ms N]
```

LAVA parameters: `CYCLES`, `IDLE_MS`, `RISE_MS`, `FALL_MS`,
`MAX_RISE_MS`, `MAX_FALL_MS` (empty means no goal).

## Results

Evidence (vote traces, snapshots, kernel log window) is kept under
`results/<suite>/run-*` next to `run.sh`. An image without BWMON nodes, without
debugfs or without a load tool SKIPs with the missing piece named; a BWMON node
that is not bound, or any failed assertion, FAILs with the device and values.
