# Sched_PELT_Util_Ramp_Decay_Validation

Checks the PELT time response of a CFS task pinned to one CPU. When the
task turns 100% busy, util_avg must rise past 80% of the CPU capacity in the
time the PELT half-life allows. When it turns light again, util_avg must
decay to a quarter of the busy value in the PELT decay time, and util_est
must follow it. It runs on every SoC, with symmetric CPU capacities or not:
the checks are pure PELT and need no capacity asymmetry.

Existing coverage and what this suite adds:

- `Sched_PELT_Util_Signal_Validation` (on main) already checks that
  util_avg orders 100% > 50% > 10% duty tasks and that it has decayed to at
  most a quarter after `--idle-ms` of sleep. It sets no time bound and does
  not look at frequency invariance or util_est.
- `Sched_PELT_Load_Change_Migration` checks the migration between capacity
  classes on asymmetric SoCs.
- This suite times the response: the ramp and the decay must each land
  inside a window computed from the PELT half-life, the CPU capacity and
  the CPUFreq range (frequency invariance), and util_est must reset, track
  util_avg and decay at the EWMA rate.

One cycle, run by `Runner/utils/sched_load_client.py phase` with the task
pinned to the selected CPU:

1. Wait (up to 10 s) for a 0.5 s window in which that CPU is at most
   `--quiet-max` percent busy.
2. Warm up light, 800 us busy every 16 ms (about 5%), for `--warm-ms`.
3. Run 100% busy for `--heavy-ms`. Every 4 ms the task samples
   `se.avg.util_avg`, `se.avg.util_est` and `se.avg.runnable_avg` from
   `/proc/self/sched`.
4. Run light again for `--light-ms`, sampling at every activation.

The task also records how much of each phase, the warm-up included, it ran
(`se.sum_exec_runtime`).

## CPU selection

`--cpu auto` (default) picks a CPU of the lowest capacity class, which is
every CPU on a symmetric SoC. It tries the highest-numbered CPU first, so
cpu0 (housekeeping, most interrupts) comes last, and takes the first CPU
whose CPUFreq policy can reach 80% of its schedutil reference frequency
(`cpufreq_policy_reach_below`). The log names the CPU, its policy state and
why it was chosen. On the lowest capacity class, the PELT clock is scaled
by both the capacity and the frequency.

## Bounds

The bounds are computed from the kernel's PELT model, not fixed numbers.

- util_avg is a geometric series over 1024 us periods with y^32 = 1/2
  (`LOAD_AVG_PERIOD`, `decay_load()` and `accumulate_sum()` in
  `kernel/sched/pelt.c`). The half-life is 32.768 ms of PELT time.
- `update_rq_clock_pelt()` (`kernel/sched/pelt.h`, applied from
  `update_load_avg()`) advances a busy rq's PELT clock by the wall time
  times `arch_scale_cpu_capacity()` / 1024 times
  `arch_scale_freq_capacity()` / 1024. An idle rq syncs it back to wall
  time.
- **Ramp:** from the util_avg u0 at the start of the busy phase to T = 80%
  of `cpu_capacity` (the `fits_capacity()` margin), PELT time is
  32.768 * log2((1024 - u0) / (1024 - T)) ms.
  - The lower bound is 80% of that time at the reference frequency
    (`cpufreq_policy_ref_khz`). No frequency invariance can run the PELT
    clock faster.
  - The upper bound is that time at `cpuinfo_min_freq`, plus 20%, plus two
    scheduler ticks (`CONFIG_HZ`, 100 when unknown), two 4 ms samples and
    10 ms.
  - Time the task did not run before the crossing (sample gaps) is added,
    times 1024 / (1024 - T), since util_avg also decays while the task
    waits.
  - The log also shows the average frequency the measured ramp implies, as
    a percentage of the reference (`ramp_speed_pct`).
  - A CPU without a CPUFreq policy keeps `arch_freq_scale` at 1024, so both
    bounds use the capacity alone.
  - Not modelled: the PELT clock follows `clock_task`, which leaves out
    time spent in interrupts (`CONFIG_IRQ_TIME_ACCOUNTING`) and, in a
    guest, steal time. Heavy interrupt load on the selected CPU slows the
    ramp. The quiet-window gate and the 20% margin cover light interrupt
    load.
- **Decay:** util_avg must fall to a quarter of its value at the first
  light sample. That sample is read before the first sleep, so it is the
  value the decay starts from and util_est resets to, even when another
  task ran on the CPU just before the light phase.
  - The lower bound is 80% of two half-lives. It applies only when the
    light phase starts at util_avg 1023 or more. Below that the rq may not
    have saturated: `update_idle_rq_clock_pelt()` (`kernel/sched/pelt.h`)
    counts the time a busy rq ran below full rate as lost idle time only
    once its util_sum reached `((LOAD_AVG_MAX - 1024) << 10) - LOAD_AVG_MAX`,
    and otherwise moves `clock_pelt` to `clock_task` at the first idle, so
    util_avg drops at once. Because util_avg is util_sum divided by
    `46718 + period_contrib`, that threshold lies between util_avg 1001 and
    1023, and only 1023 proves it for every `period_contrib`. The log says
    when the lower bound was not applied; the upper bound is still judged.
  - The upper bound is the decay from that value toward the level the
    light load can hold, 1024 times its measured run share, plus 20%, the
    margin above and one 16 ms period.
- **Warm-up:** util_avg at or above the ramp target after the warm-up is a
  decay defect when the warm-up ran so little of the time that PELT leaves
  at most 1024 times that share plus 32 (one activation) below the target.
  The series forgets its earlier state within the warm-up (at least 500 ms,
  about 15 half-lives), so that cycle FAILs. When the warm-up share is
  unknown or too high, the cycle is retried instead.
- **util_est** is checked only when `/proc/<pid>/sched` exposes it
  (`se.avg.util_est`, or `se.avg.util_est.ewma` before v6.9).
  `util_est_update()` in `kernel/sched/fair.c` resets the EWMA up to
  util_avg at a sleeping dequeue and then moves it a quarter of the way
  down at each one. The reset normally happens at the first light
  activation, or a later one when the first saw no PELT change
  (`UTIL_AVG_UNCHANGED`). So util_est must:
  - reset within the first three light activations: a sample whose
    util_est is at least the util_avg the previous activation started with
    (`sched_samples_est_reset`, `UTIL_EST_MARGIN` of slack);
  - never be more than `UTIL_EST_MARGIN` (10) below util_avg in a light
    sample, from the reset sample to the util_avg crossing;
  - fall to the quarter within the bound from replaying that EWMA
    (`sched_util_est_decay_ms`), plus the same margins.

  `util_est_update()` skips a decrease while the task's
  `se.avg.runnable_avg` is more than `UTIL_EST_MARGIN` above its util_avg
  ("we cannot grant that thread got all CPU time it wanted"). A held
  dequeue leaves the EWMA unchanged for one activation, and because
  util_avg keeps falling every later step is at least as large, so each
  hold delays the crossing by at most one period. The bound is therefore
  extended by one 16 ms period for every light sample before the util_est
  crossing at which runnable_avg is more than 10 above util_avg while the
  EWMA could still fall, and the verdict line says so. util_est never
  reaching the quarter in the light phase is a FAIL whatever the holds.

  A missing util_est is logged, not judged. With `NO_UTIL_EST` in debugfs
  `sched/features`, the check is skipped and the log says so.

Every verdict line prints the measured time, the start and end values and
the bounds. The console shows the busy samples up to the crossing, the
first 400 ms of light samples (`t_ms cpu util_avg util_est`) and the
inputs behind each bound.

KPIs, per cycle and as count/min/median/max: ramp time, implied ramp
frequency, busy util_avg, decay time and util_est decay time. The KPI table
also has the light-phase start value. The last line counts the ramp, decay
and util_est verdicts, and how many util_est decays were timed.

## Not judged (no FAIL)

A cycle is retried, up to twice `--iterations` attempts, when:

- the selected CPU's policy cannot reach 80% of its reference frequency
  (powersave, userspace at a low speed, a low or thermally capped
  `scaling_max_freq`), so the policy rather than PELT sets the ramp;
- no quiet window was found;
- the task ran less than `--min-share` percent of the busy phase;
- the task did not run for part of the last 160 ms of the busy phase (a
  sample gap): the light phase would start from a lowered util_avg and a
  raised runnable_avg;
- other tasks ran more than 10% of the CPU in the first 480 ms of the
  light phase (the `/proc/stat` busy share of the CPU minus the task's own
  run share, printed for every cycle). While they run, the sleeping task's
  PELT clock (`cfs_rq_clock_pelt()`) advances at capacity times frequency
  rate, not wall rate, so util_avg and util_est decay more slowly than the
  upper bounds assume;
- util_avg after the warm-up is already above the ramp target while the
  warm-up share is unknown or too high to call it a decay defect.

Within a judged cycle a check is not judged, and the log says why, when:

- ramp: util_avg never crossed the target, but the time not run makes the
  bound longer than the busy phase;
- decay: the light load ran so much of the time that util_avg settles above
  the quarter;
- util_est decay time: the light load ran so much of the time that there
  is no bound, or `NO_UTIL_EST` is set.

No cycle is started once `--budget-s` would be exceeded. The verdict
covers the cycles that ran.

## Results

- SKIP, only when no check failed:
  - python3 is missing;
  - no cycle could be judged, or no judged cycle gave a ramp verdict, or
    none gave a decay verdict (a PASS needs at least one of each), or
    util_est is exposed but its decay was never timed;
  - util_avg is unavailable. `/proc/<pid>/sched` and debugfs `sched/debug`
    both come from `kernel/sched/debug.c`, so there is no other source.
- FAIL:
  - a ramp, decay or util_est check above failed in a judged cycle;
  - util_avg did not decay in the warm-up (see above);
  - the workload client failed;
  - `--heavy-ms` is shorter than the ramp upper bound;
  - the kernel logged a fault attributed to the scheduler paths
    (`sched_kernel_fault_check`). Other faults are only reported.
- PASS: every judged cycle passed every check that ran.

## Usage

Standalone on the target, the same assertions as under LAVA:

```
cd Runner/suites/Kernel/Scheduler/Sched_PELT_Util_Ramp_Decay_Validation
./run.sh [--iterations N] [--cpu N|auto] [--warm-ms MS] [--heavy-ms MS]
         [--light-ms MS] [--quiet-max PCT] [--min-share PCT] [--budget-s S]
```

No scheduler tunable is changed. CPUs are `Cpus_allowed_list` of the shell
intersected with the online mask, without `isolated` CPUs. Evidence goes to
`results/Sched_PELT_Util_Ramp_Decay_Validation/run-*/`: the client output
per cycle, the compacted samples, the capacity table, the KPI table and
the kernel log.

## Kernel source

- `kernel/sched/pelt.c`: `decay_load`, `accumulate_sum`,
  `___update_load_sum`, `___update_load_avg`.
- `kernel/sched/pelt.h`: `update_rq_clock_pelt`,
  `update_idle_rq_clock_pelt`.
- `kernel/sched/fair.c`: `update_load_avg`, `util_est_update`,
  `util_fits_cpu` (`fits_capacity`).
- `drivers/base/arch_topology.c`: `topology_set_freq_scale`,
  `capacity_freq_ref`.
- `kernel/sched/debug.c`: `/proc/<pid>/sched` fields.
