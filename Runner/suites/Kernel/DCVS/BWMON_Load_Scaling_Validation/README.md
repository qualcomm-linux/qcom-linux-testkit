# BWMON_Load_Scaling_Validation

Checks that every Qualcomm bandwidth monitor (`qcom-bwmon`,
`drivers/soc/qcom/icc-bwmon.c`) votes in step with the memory traffic it
measures, and shows which CPU cluster each monitor tracks.

## Method

The CPU clusters come from the runtime topology (`topology/cluster_id`, else
the CPUFreq policy). For every cluster the suite runs three load steps, with
one worker, half and all of the cluster's CPUs, then one step on all online
CPUs when there is more than one cluster. Each worker repeats lmbench
`bw_mem <size>m rd`, pinned to its CPU, on a buffer of at least twice the
largest CPU cache. A step loads for `STEP_SECONDS` (the first second is the
ramp and is not judged) and is followed by `REST_SECONDS` idle.

Every step logs to the console:

- the CPUs, the bw_mem rates and the aggregate bandwidth of the workers;
- the median and maximum vote of every monitor;
- the vote changes of the load and rest windows with their times.

At the end it logs the step table (one column per step) and, when the
`icc_bwmon:qcom_bwmon_update` tracepoint exists, the bandwidth each monitor
measured in every step, for the ramp second (`s<step>`) and the judged part
(`j<step>`). The tracepoint values separate a monitor that sees little
traffic from one that measures the traffic but votes low.

## Verdict

- A monitor whose median vote stays at or below its idle maximum in every
  step: FAIL. The idle window comes before any load, so its maximum holds
  no load tail. It follows no cluster's traffic; its highest sample is
  logged as evidence but one sample above idle does not pass. A step median
  at the top OPP counts as raised when the idle median is below it.
- The steps a monitor followed are named in its PASS line. For an LLCC
  monitor (`qcom,*-llcc-bwmon`), which counts the DDR traffic of every
  master, a step does not count when its ambient vote (the higher median
  of the rest window before it, the idle window for the first step, and
  the one after it, `rest_median_kBps` in `steps.tsv`) is above the idle
  maximum and the step median is within one OPP of it: the vote sat at
  the level the other masters' traffic sets between the steps, not at a
  response to that step's load. Such steps are logged as
  `[BWMON-FOLLOW] ... did not follow ... above its ambient votes` with
  their median and ambient vote. An LLCC monitor left with no followed
  step: FAIL. One that follows the cluster0 and all-CPU steps but not
  cluster1 passes and names only those steps. A CPU monitor has no
  ambient vote: it counts its own cluster's traffic, and a vote it holds
  high after a step (the zero-traffic hold of kernel#1732) must not
  exclude its own steps or hide a later drop.
- Vote order under a growing offered load. The offered load grows from
  every smaller step of a cluster to a larger one (more workers), and from
  a cluster's full step to the all-CPU step. The bw_mem rate does not decide
  this: it follows the bus frequency the vote selects, so a vote that drops
  would hide its own drop. A pair is judged when the smaller step's median
  vote is at least two OPPs above the idle maximum and, for an LLCC
  monitor, more than one OPP above the ambient vote around that step (as
  defined above): a level the monitor tracks. An LLCC monitor whose vote
  under a step stays at the level the other masters' traffic sets between
  the steps did not follow that step's load, and the pair is logged as
  `[BWMON-ORDER] ... not judged` with that ambient vote.
  When the larger step lowers that vote by more than one OPP:
  - FAIL, unless the larger step's median vote is within one OPP of the vote
    the driver computes from the bandwidth the monitor measured itself
    (`icc_bwmon:qcom_bwmon_update`, the lowest OPP at or above it), that
    bandwidth was recorded for both steps and fell, and the workers' bw_mem
    rate fell by more than 10% with it (or the pair ends at the all-CPU
    step, whose rate is not comparable, or no bw_mem rate was recorded, as
    with the `dd` fallback). A measurement that fell while the workers' rate
    held between two steps of one cluster FAILs: the monitor measured less
    while the workers moved as much, it undercounted the traffic (a known,
    intermittent instance is qualcomm-linux/kernel#1749). The driver leaves
    an OPP only after windows below the next lower one, so a vote following
    a measurement between two OPPs alternates between them. When the
    measurement changes from window to window, the vote of a step moves over
    more than one OPP between the polls (`vote_min_kBps` to `vote_max_kBps`
    in `steps.tsv`) and the median of those polls is no order evidence; then
    the larger step's highest vote replaces its median: it must reach,
    within one OPP, the vote its median measurement selects, and stay within
    one OPP of the smaller step's highest vote, and the measurement and
    bw_mem rate conditions above apply as well. The measured value of a step
    is the median of the events after the ramp second (`j<step>`). A step
    without such an event held its vote, which proves only the thresholds of
    its last ramp event: at least its `down_kbps` for the smaller step,
    below its `up_kbps` for the larger one. Without the tracepoint every
    such drop FAILs.
  - A drop that follows the measured bandwidth this way is unverified:
    logged as `[BWMON-ORDER]` with both measurements, the driver's vote for
    the larger one and the bw_mem rates of both steps, and an order SKIP
    for the monitor. The vote logic is consistent, but the bw_mem rate
    follows the bus frequency the vote selects, so whether the traffic fell
    needs a reference independent of the driver.
  A monitor with no judged pair SKIPs the order check. When no monitor has
  a judged pair and nothing failed, the suite result is SKIP; otherwise the
  SKIP lines of the unjudged monitors stay in the log next to the suite
  result.

  Future check: a traffic reference independent of the bwmon driver, such
  as per-cluster CPU PMU bus or memory access counts (`perf stat -C`) or the
  LLCC PMU, would decide the unverified drops.
- A monitor at its top OPP while idle: SKIP.
- Unbound drivers or interconnect and qcom-bwmon kernel errors: FAIL.

## Requirements

- Enabled `qcom,*-cpu-bwmon`, `qcom,*-llcc-bwmon`, `qcom,msm8998-bwmon` or
  `qcom,sdm845-bwmon` nodes bound to `qcom-bwmon` (`CONFIG_QCOM_ICC_BWMON`).
- debugfs on `/sys/kernel/debug` (`CONFIG_DEBUG_FS`, `CONFIG_INTERCONNECT`).
- lmbench `bw_mem` (or `dd`) and `taskset`. Without `taskset` the steps are
  not pinned, and the cluster mapping is not meaningful.
- Optional: tracefs for the measured bandwidth.
- Root.

## Usage

```sh
./run.sh [--step-seconds 4] [--rest-seconds 3]
```

LAVA parameters: `STEP_SECONDS`, `REST_SECONDS`.

## Results

Evidence is kept under `results/<suite>/run-*` next to `run.sh`:

- `steps.tsv`, one row per step and monitor, with the median, maximum and
  minimum vote of its load window and the median and maximum vote of the
  rest window after it;
- `votes.txt`, the sampled votes;
- `bwmon-trace.txt` and `events-<device>.txt`, the tracepoint events;
- the kernel log window.
