# Schedutil_Uclamp_Frequency_Validation

Checks that per-task utilization clamps reach the run queue clamps schedutil
reads for the task's CPU and steer the schedutil frequency of each CPUFreq
policy. The `sched_setattr()` argument checks (out-of-range values, min
above max, struct size) are in `Kernel/Scheduler/Sched_Uclamp_ABI_Validation`.

For every policy with an allowed online CPU (governor switched to schedutil
for the test when needed), `Runner/utils/sched_load_client.py uclamp` forks
one task pinned to the policy's highest allowed CPU (capacity `C` from
`cpu_capacity`, 1024 when absent). The parent, which samples the policy,
stays on a CPU outside the policy when there is one. After the fork it sets
its own uclamp.max to 0, so on a SoC with one policy its own runs cannot
raise the frequency of the policy it shares with the clamped task.

The first accepted clamp request on a boot enables the kernel's uclamp
static key (`sched_uclamp_enable()`), which stays enabled until the next
boot: the run queue clamp accounting then runs on every enqueue and dequeue,
also for the tests that run later.

The task runs six phases. Before each one the task is idle for 400 ms, so its
PELT signals decay and the frequency falls under schedutil's own control.

The policy limits are never written during the run. On a policy without
fast switching, a limit change makes `sugov_limits()` call
`cpufreq_policy_apply_limits()`, which moves the frequency to the new limit
through the driver without updating schedutil's `sg_policy->next_freq`. The
next schedutil update sees `need_freq_update` set. If its request resolves
to the stale `next_freq`, `sugov_update_next_freq()` returns false and the
request is not re-sent. It is only re-sent when the driver sets
`CPUFREQ_NEED_UPDATE_LIMITS`, and neither `qcom-cpufreq-hw` nor
`scmi-cpufreq` does. The frequency then stays where the limit change left
it until schedutil's own request changes.

The task reads `scaling_cur_freq` itself, at the end of each light run window
(8 ms busy every 32 ms) or every 10 ms while CPU bound. Every sample is
therefore taken while the task is runnable and its clamp is in the rq clamp
aggregation. It also reads `se.avg.util_avg` and `se.avg.util_est` from
`/proc/self/sched`: with every CPU-bound sample, and every fourth light
window, so the light load stays near its 25% duty cycle. Each verdict line
shows the medians of these PELT signals and the frequency at the start of
the phase. The log shows the policy's driver and schedutil `rate_limit_us`.

| phase | load | clamp request | per-CPU check (input trace) | frequency check |
|---|---|---|---|---|
| 0 | light | none | reference share for phases 1 and 2 | baseline median; frequency boost checks need it below the cap |
| 1 | light | min=1024 | run queue uclamp.min read at least 1024, clearly more often than in phase 0 | median >= the cap frequency (others of the policy <= 30% busy, phase 0 below it) |
| 2 | light | min=C/2 | run queue uclamp.min read at C/2, clearly more often than in phase 0 | median >= resolve(cpuinfo_max_freq * C/2 / C) (others <= 30% busy, phase 0 below it) |
| 3 | heavy | min=0 | - | unclamped CPU-bound reference |
| 4 | heavy | max=C/2 | run queue uclamp.max at most C/2 | median <= resolve(ref_max * C/2 / C) and below phase 3, when decidable |
| 5 | light | reset (-1) | run queue uclamp.max above C/2 again | clamps read 0/1024 and median below the cap |

How the expected frequencies are derived:

- schedutil requests `ref * util / C`: `get_next_freq()`, with
  `sugov_effective_cpu_perf()` taking `max(uclamp.min, min(1.25 * util,
  uclamp.max))`.
- `ref` is `arch_scale_freq_ref()` (`capacity_freq_ref`,
  `drivers/base/arch_topology.c`): the larger of `cpuinfo_max_freq` and the
  highest table frequency, boost entries included whether boost is enabled
  or not (`cpufreq_policy_ref_khz`). `cpuinfo_max_freq` is used as the lower
  bound for the minimum checks and the full value as the upper bound for the
  maximum check.
- `resolve()` is `cpufreq_policy_resolve_khz`, which follows
  `cpufreq_driver_resolve_freq()` with `CPUFREQ_RELATION_LE`. It picks the
  lowest table frequency at or above the request within the observed
  `scaling_max_freq`, and skips the frequencies the energy model marks
  inefficient (`energy_model_inefficient_khz`, from
  `<debugfs>/energy_model/<pd>/ps:<kHz>/inefficient`; debugfs is mounted for
  the test when needed and unmounted after).
- When the energy model debugfs is unreadable, the uclamp.max limit allows
  one table step above the computed frequency, and the log says why.
- Expectations use the effective clamps from `/proc/<pid>/sched`.
  `sched_util_clamp_min`/`max` and cgroup limits are reported and left
  unchanged.
- `sched_getattr()` readbacks are checked after every request.

## Per-CPU clamp checks

schedutil runs a shared policy at the highest request of its CPUs
(`sugov_next_freq_shared()` evaluates every CPU of the policy with
`sugov_get_util()`). One CPU whose input is high holds the whole policy at
that level, whatever the clamped task asks for. The clamps are therefore
judged first where they act, on the task's CPU, from the inputs schedutil
reads there.

As root with kprobe events, a return probe on `effective_cpu_util()`
(`cpu_util`) records, for every schedutil evaluation of a policy CPU, the
CFS utilization passed in (`cfs`, the highest of `util_avg`, `runnable_avg`
and `util_est`), the CPU utilization with RT, DL and IRQ added (`ret`) and
the run queue's aggregated minimum (`min`: uclamp.min, IRQ and deadline
bandwidth) and maximum (`max`: uclamp.max, at most the capacity). The
request of a CPU is `perf = max(min, min(ret + ret / 4, max))`, as
`sugov_effective_cpu_perf()` computes it (`sched_trace_util_inputs`). The
probe on `sugov_effective_cpu_perf()` is not used: schedutil's own call is
inlined, and the out-of-line copy serves energy-aware placement. Phases 0,
1, 2 and 5 count the events from the clamp change to the end of their
500 ms trace window. Phase 4 is traced to its end and counts the events
from `--settle-ms` after the clamp change to the end of the phase: the same
time span as the samples its median judges. Each check needs at least 10
evaluations of the task CPU:

- phases 1 and 2: the run queue uclamp.min is the task's effective
  uclamp.min while the task is queued and drops while it sleeps, so it is
  read in part of the evaluations of the task CPU. A queued RT task raises
  it too (`sched_util_clamp_min_rt_default`, 1024 by default), so the share
  is compared with the unclamped phase 0 at the same level: phase 1 counts
  the evaluations at or above 1024, phase 2 those at exactly C/2. PASS
  needs at least 3 such evaluations, at least 100 per mille of them, and at
  least twice and 50 per mille more than phase 0's share. FAIL when none is
  while the task ran there (at least 10%). Not judged when phase 0 has
  fewer than 10 evaluations of the task CPU (its share is then unknown), and
  otherwise not judged with both shares;
- phase 4: the run queue uclamp.max is at most the task's effective
  uclamp.max (capped at the capacity) in at least half of the evaluations of
  the task CPU. Otherwise the CPU's tasks in the judged window are taken
  from `sched_switch`: when tasks other than the clamped task, the sampler
  and the idle task ran more than 10% of it there, the check is not judged
  and they are named, because the run queue uclamp.max is the highest of
  the queued tasks' and theirs is the default 1024 (unless their own clamps
  or cgroup limit it). Before it FAILs, the log shows:
  - the CFS bandwidth throttling over phase 4 (`CGSTAT`, from the
    workload's `--cgroup-stat-phases 4`): every cgroup v2 group with a
    `cpu.max` quota and every group of the task's cgroup chain, with its
    `cpu.max` and the `nr_throttled` and `throttled_usec` deltas of its
    `cpu.stat`;
  - the task CPU's run queue minimum in the window and how many
    evaluations read it at the capacity (on IRQ saturation
    `effective_cpu_util()` returns min = max = capacity);
  - the kernel log lines since the iteration started that mention
    `uclamp_rq_dec_id`, `kernel/sched/core.c` or `kernel/sched/fair.c`;
  - every task sched/debug lists for the task CPU in the phase 4 snapshot,
    in any state (`sched_debug_cpu_tasks`).

  The check is not judged when the snapshot shows a throttled cfs_rq on the
  task CPU, when a group throttled during phase 4 holds a task that ran on
  the task CPU in the window (a throttled task stays off `nr_running` and
  `h_nr_queued` but keeps its uclamp bucket in the run queue clamp), or
  when the evaluations above the level all read the IRQ-saturation
  minimum. FAIL otherwise, with that share and the task CPU's sched/debug
  summary (queued CFS tasks and those not delayed, tasks in state R);
- phase 5: after the reset the run queue uclamp.max is above C/2 in at least
  half of the evaluations (the run queue keeps the last uclamp.max while
  idle). FAIL otherwise. Not judged when the sampler, at uclamp.max 0,
  shares the task CPU (one allowed CPU): the run queue then reads 0 while
  only the sampler is queued and keeps 0 when the CPU idles after it.

A phase 4 median at or below the uclamp.max level, and below the unclamped
phase 3 median, PASSes whatever the other CPUs of the policy asked for: they
can only raise a shared policy's frequency. A median above the level is
decidable when, over the judged window, every other CPU of the policy asked
for at most the clamp level: its last
perf at most the level and at most a tenth of its evaluations above it. A
one-CPU policy is always decidable. When another CPU held the policy higher,
a median above the level is not judged and the log names each such CPU with
its highest perf,
its share of evaluations above the level, where its input came from (the
run queue minimum, CFS utilization, or the RT, DL and IRQ part) and its
sched/debug summary, plus the policy frequency that level maps to. It is
not judged either when the trace buffer overran, because the inputs of the
other CPUs are then incomplete.

A median above the level is cross-checked against schedutil's own raw
requests (`sugov_request`) before it FAILs. The raw request is the highest
one in the judged window, or, when there is none (`get_next_freq()` skips
the call while the raw frequency is unchanged), the last one made after the
clamp change, which is still in force. A CPU's request is at most its bound
`max(min, max)` whatever its utilization: `sugov_get_util()` adds the
iowait boost to the utilization (`max(util, boost)`) before
`sugov_effective_cpu_perf()` caps it at the run queue maximum. The input
lines therefore carry each CPU's highest bound in the window (`bound_max`).
When the raw request is above `ref_max * level / C`:

- if some policy CPU's bound was above the level, the check is not judged
  and the log names those CPUs: an input the model leaves out there, such
  as the iowait boost, can explain the request;
- if every policy CPU's bound stayed at most the level, schedutil asked for
  more than any clamped input allows, and the FAIL names the raw request.

It is not judged when schedutil made no raw request after the clamp
change. Otherwise the FAIL names the raw requests.

Without the input trace (not root, no `CONFIG_KPROBE_EVENTS`, the probe
cannot be enabled), the per-CPU checks do not run. The phase 4 frequency
check then runs for one-CPU policies, and for policies whose other CPUs are
quiet in the phase 4 sched/debug snapshot (CFS utilization plus 25% at most
the clamp level, no RT task queued; sched/debug shows no RT, DL or IRQ
utilization). Otherwise that check is SKIP with the reason.

As root with `CONFIG_SCHED_DEBUG`, the workload copies
`<debugfs>/sched/debug` 500 ms into phases 0 and 4 (`--snapshot-from`). The
log shows for phase 4, per policy CPU, the root cfs_rq `util_avg`, `runnable_avg`,
`util_est`, the queued CFS tasks of the hierarchy (`h_nr_queued`), those not
delayed for dequeue (`h_nr_runnable`), the queued RT and DL tasks, the task
groups throttled by CFS bandwidth control and the tasks in state R with
their task group (`sched_debug_cpu_summary`). A task throttled at return to
user space stays in state R off the cfs_rq; it is parked by the fair class
(`throttle_cfs_rq_work()`, `dequeue_task_fair()`) without the core
`dequeue_task()`, so its uclamp buckets stay in the run queue clamps.

A root cfs_rq that counts more runnable tasks than queued ones
(`h_nr_runnable` above `h_nr_queued`; a task delayed for dequeue is queued
but not runnable, so the kernel keeps it at most equal), or, on a kernel
without `h_nr_runnable`, a root `runnable_avg` of at least nine tenths of
the capacity with `nr_running` 0 and no task in state R, is a runnable
accounting leak in the kernel (`sched_debug_runnable_leak`). The PELT
`runnable_avg` follows `h_nr_runnable`, so the leaking CPU reports full
utilization to schedutil while idle. The log names it as "root cfs_rq
h_nr_runnable N > h_nr_queued M: runnable accounting leak (kernel)" next to
a policy CPU that holds the phase 4 frequency, and in the phase 0 at-cap
warning (from the phase 0 snapshot). That warning also gives the highest CFS
utilization schedutil read on the task CPU in phase 0 next to the task's
own `util_avg`. `Kernel/Scheduler/Sched_CFS_Runnable_Accounting` checks
this accounting directly.

## Diagnostics (no verdict)

schedutil requests the highest frequency of all CPUs of a shared policy.
Each CPU's request is bounded by its rq clamp aggregation and raised by IRQ
and deadline bandwidth. So a phase can run higher than the clamped task
alone asks for:

- an RT task on any CPU of the policy (its uclamp.min is
  `sched_util_clamp_min_rt_default`, 1024 by default);
- another CFS task with a higher uclamp.max on the load CPU;
- IRQ or deadline load.

The log therefore shows:

- `sched_util_clamp_min`, `sched_util_clamp_max` and
  `sched_util_clamp_min_rt_default`;
- before each iteration, up to 20 SCHED_FIFO, SCHED_RR and SCHED_DEADLINE
  threads whose last CPU is in the policy (`sched_rt_dl_tasks`, from
  `/proc/<pid>/task/<tid>/stat`), the most CPU time first.

Each phase also logs its preconditions, read by the workload while it runs:

- the governor at the phase start and end;
- the policy minimum: `scaling_min_freq` is `policy->min`, the highest
  frequency QoS minimum request, and every change during the phase is listed
  (ms after the clamp change:kHz);
- the clamped task's cgroup (`/proc/<pid>/cgroup`) and the `cpu.uclamp.min`
  and `cpu.uclamp.max` of that cgroup and its parents.

A user-space resource manager can change all three while the test runs. For
example the userspace resource manager (`urm`, its log line names its pid)
moves new processes into its `focused.apps` cgroup and its boost signals
write `scaling_min_freq`, `scaling_max_freq` and cgroup `cpu.uclamp.*`.

As root, a private tracefs instance records the first 500 ms of phases 0,
1, 2 and 5 and all of phase 4 (`--trace-full-phases 4`), from just before
the clamp change, on every CPU. It has a mono clock and a 4 MiB per-CPU
buffer. It records:

- `power/cpu_frequency`, `power/cpu_frequency_limits` and
  `sched/sched_switch`;
- when the kernel has kprobe events (`CONFIG_KPROBE_EVENTS`), best-effort
  probes in the group `tkuclamp<pid>`:
  - `sugov_request`: a return probe on `cpufreq_driver_resolve_freq()`
    with the policy pointer, the frequency schedutil computed before table
    resolution and the table frequency it resolved to (an entry probe
    without the result where return probes are unavailable).
    `get_next_freq()` calls it only when that raw frequency changed (or a
    limit update is pending), so each event is a new raw request;
  - `cpufreq_target` and `cpufreq_fast`: the requests that reach the cpufreq
    core (`__cpufreq_driver_target()`, `cpufreq_driver_fast_switch()`), with
    the policy pointer;
  - `cpu_util`: on return from `effective_cpu_util()`, the CFS utilization
    passed in, the run queue's aggregated minimum (uclamp.min, IRQ and
    deadline bandwidth) and maximum (uclamp.max) performance it hands
    schedutil and the utilization it returns (the per-CPU checks above).

  `cpu_util` is filtered to the policy CPUs. Energy-aware wakeup placement
  and `sched_cpu_util()` call the same function, some with no minimum and
  maximum pointers, so only the calls made from schedutil (the caller a
  return probe prints) are counted.

A summary is printed when phase 0 runs at the cap, or when phase 4 runs
above its uclamp.max level (`sched_trace_cpu_activity`). It gives:

- the tasks that ran on the policy CPUs, with their class, priority,
  runtime and share of the window;
- the policy's frequency changes (the per-CPU events of one change merged),
  with their time after the window start, the CPU that emitted them and the
  task that ran there (`by=`, the sugov kthread for a slow-switch policy);
- the policy limit updates (`limits`, with the task that made them);
- schedutil's raw requests per policy pointer: a remote CPU can evaluate
  another policy (`dvfs_possible_from_any_cpu`), so the requests are grouped
  by policy and attributed to this one by its `sugov:<cpu>` kthread's
  targets (`owner=sugov:<cpu>`), or, without targets, when most of them
  follow, on the same CPU and within 1 ms, a schedutil `cpu_util` event of
  a policy CPU (`owner=eval`): schedutil reads the inputs of every CPU of
  the policy just before it computes the request, so policies with the same
  frequency table are told apart. Each group has the number, range and last
  raw request, the resolved range and the CPUs that evaluated it;
- the cpufreq targets with their writer;
- per policy CPU the highest uclamp minimum and the lowest and highest
  uclamp maximum the run queue had (`util`).

The kprobe events are created and removed with `tracefs_kprobe_add` and
`tracefs_kprobe_remove` (`Runner/utils/functestlib.sh`).

So a phase 4 above its level shows whether schedutil asked for more than the
clamp (`request`) or whether something else set the frequency (`target` or
`limits` by another task). The raw trace of an iteration with a summary, a
per-CPU FAIL or a policy held by other CPUs is kept as
`<policy>-it<N>.trace`, with the per-phase inputs
(`<policy>-it<N>-p<phase>-inputs.txt`, phase 0's at the phase 1 and 2
levels as `<...>-p<phase>-inputs.txt.p0`) and the task CPU's activity in
the phase 4 window (`<policy>-it<N>-p4-load.txt`). The others are deleted.
The instance and the kprobe events are removed on exit. The verdicts use
the `cpu_util` inputs, the `sched_switch` shares of the task CPU and, for
the phase 4 cross-check, the `sugov_request` raw requests.

KPI: `kpi.txt` has one line per policy, iteration and judged phase: for
phases 1 and 2 the median and the expected minimum frequency and the time
to reach the cap (`min<clamp>_at_cap_ms`, from the frequency after the idle
gap, -1 when never), for phase 4 the median, the expected maximum and the
unclamped phase 3 median. p10 and p90 are in each phase's summary line on
the console, next to the frequency change series.

## Not judged (no FAIL)

- **Any phase:** not judged when the governor was not schedutil throughout
  the phase.
- **Policy minimum:** a phase is not judged when the policy minimum during
  its judged samples was at or above the frequency the check expects
  (phases 1 and 2: the boost level; phase 4: above the uclamp.max level;
  phase 5: at the cap). `cpufreq_driver_resolve_freq()` clamps schedutil's
  request to `policy->min`, so the floor sets the frequency. The log names
  the floor, the task of the matching `cpu_frequency_limits` event or that it
  was set before the trace, and a running `urm`. Phase 0 at the cap
  mentions the floor too.
- **Boost checks (phases 1, 2 and 5):** not judged when the unclamped light
  load already runs at the cap, or another CPU of the policy was more than
  30% busy. Phases 1 and 2 are not judged either when the unclamped phase 0
  median is already at or above the frequency the boost expects.
- **uclamp.max frequency check:** not judged when the unclamped CPU-bound
  load does not run above the clamp level, another CPU of the policy was
  more than 30% busy, the input trace shows another CPU of the policy
  asking for more than the clamp level in the judged window, the trace
  buffer overran, schedutil's raw request was above the level while a
  policy CPU's bound `max(min, max)` was above it too, or no raw request was
  made (see Per-CPU clamp checks).
- **Reset check:** not judged when the policy CPUs were busy.
- **Per-CPU checks:** not judged with fewer than 10 schedutil evaluations of
  the task CPU in the window, for phases 1 and 2 when the task ran less than
  10% there, phase 0 has fewer than 10 evaluations or the share is not
  clearly above phase 0's, for phase 4 when other tasks ran more than 10% of
  the window on the task CPU or CFS bandwidth throttling or IRQ saturation
  explains the clamp, and for phase 5 when a cgroup keeps uclamp.max at or
  below C/2 or the sampler shares the task CPU.

## Results

- SKIP:
  - python3 is missing;
  - there is no CPUFreq policy;
  - no policy could be measured (no allowed CPU, no schedutil, fewer than
    two frequencies);
  - `sched_setattr()` returns `EOPNOTSUPP` and the kernel config does not
    have `CONFIG_UCLAMP_TASK=y` (with it, `EOPNOTSUPP` is a FAIL);
  - no uclamp.max check (per-CPU or frequency) could be judged on any
    policy: the result is not a plain PASS without it.

  Any of these is SKIP only when no check failed. Without the input trace a
  shared policy's phase 4 frequency check is a SKIP record of its own. The
  log ends with a coverage line: the uclamp.min, uclamp.max and reset checks
  judged, each split into policy frequency checks and per-CPU run queue
  clamp checks.
- FAIL:
  - a clamp request failed or reads back wrong, or `sched_setattr()`
    returned `EOPNOTSUPP` with `CONFIG_UCLAMP_TASK=y`;
  - a per-CPU clamp check failed: schedutil did not read the task's clamp
    in its CPU's run queue;
  - a judged frequency check failed;
  - the client failed or left its task behind;
  - a scheduler or schedutil kernel fault was logged.
- PASS: every judged check passed and at least one uclamp.max check (per-CPU
  or frequency) was judged. Only the uclamp.max limit is required: the
  uclamp.min boost and the reset are judged when they are observable on the
  target (for example not when the unclamped light load already runs at the
  cap), and a check that is not judged names its reason in the log. The
  coverage line gives the number of judged checks of each kind, and when
  no uclamp.min, no reset or no uclamp.max frequency check was judged the final
  log line says "PASS with partial coverage" and names them; the `.res`
  result is PASS either way.

## Usage

Run standalone on the target, as root. The assertions are the same as
under LAVA:

```
cd Runner/suites/Kernel/DCVS/Schedutil_Uclamp_Frequency_Validation
./run.sh [--iterations N] [--phase-ms MS] [--settle-ms MS] [--policies LIST]
```

A policy whose governor was switched to schedutil gets its governor back on
exit, also on a signal. For the userspace governor, its `scaling_setspeed`
request is restored as well. The limits are not restored, because the test
never writes them. Writing a saved maximum back could lift a cap that a
cpufreq cooling device or the user set while the test ran.

Evidence is saved to `results/Schedutil_Uclamp_Frequency_Validation/run-*/`.

## Kernel source

- `kernel/sched/syscalls.c`: `__setscheduler_uclamp`, `sched_getattr`,
  `sched_uclamp_enable`.
- `kernel/sched/core.c`: `uclamp_rq_inc`, `uclamp_rq_dec_id`,
  `uclamp_idle_value`, `uclamp_eff_value`.
- `kernel/sched/debug.c`: `print_cfs_rq`, `print_task`.
- `kernel/sched/cpufreq_schedutil.c`: `get_next_freq`, `sugov_get_util`,
  `sugov_effective_cpu_perf`, `sugov_hold_freq`, `sugov_update_next_freq`,
  `sugov_next_freq_shared`, `sugov_limits`; `include/linux/cpufreq.h`:
  `cpufreq_policy_apply_limits`; `drivers/cpufreq/qcom-cpufreq-hw.c` and
  `scmi-cpufreq.c` driver flags (no `CPUFREQ_NEED_UPDATE_LIMITS`).
- `kernel/sched/fair.c`: `effective_cpu_util`.
- `drivers/base/arch_topology.c`: `capacity_freq_ref`.
- `kernel/power/energy_model.c`: `em_compute_costs`,
  `em_cpufreq_update_efficiencies`; `include/linux/cpufreq.h`:
  `cpufreq_frequency_table_target`.
- `drivers/thermal/cpufreq_cooling.c`: `cpufreq-cpuN` cooling devices.
- `drivers/cpufreq/cpufreq.c`: `show_scaling_cur_freq` reports `policy->cur`
  on arm64.
