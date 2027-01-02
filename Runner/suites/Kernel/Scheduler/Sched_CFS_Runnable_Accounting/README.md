# Sched_CFS_Runnable_Accounting

Checks the CFS runnable task accounting of every CPU's root cfs_rq. A CFS
task that blocks is dequeued at once, or, when it is not eligible and the
`DELAY_DEQUEUE` feature is on, kept queued as "delayed" until it is picked
again. `h_nr_queued` counts the queued tasks of the hierarchy, delayed ones
included, and `h_nr_runnable` those not delayed (`kernel/sched/fair.c`), so
`h_nr_runnable` never exceeds `h_nr_queued`.

When a dequeue does not drop `h_nr_runnable`, the count only grows. The
group entity's `runnable_weight` and the root PELT `runnable_avg` follow
it, so an idle CPU reports a runnable_avg near its capacity:
`cpu_util_cfs_boost()` hands that to schedutil, which keeps the CPU's
policy at a high frequency, and load balancing sees busy CPUs that are
idle.

The test, as root:

1. copies `<debugfs>/sched/debug` and summarizes the root cfs_rq of every
   online CPU (`sched_debug_cpu_summary` in `Runner/utils/lib_sched.sh`:
   `cfs_queued` is `h_nr_queued`, `cfs_runnable` is `h_nr_runnable`);
2. runs one worker per allowed CPU (pinned with `taskset` when available)
   that forks and execs `cat /dev/null` `--forks` times (default 200) and
   waits for each child, so the worker blocks and is dequeued and enqueued
   in every cycle;
3. copies sched/debug again.

sched/debug reads the counters without the run queue lock, so one copy can
catch a transient. A CPU is judged when its root cfs_rq printed
`h_nr_runnable` in both copies (an idle root cfs_rq whose signals have
decayed leaves the leaf list and is not printed).

## Results

- FAIL: a CPU's root cfs_rq has `h_nr_runnable` above `h_nr_queued` in both
  copies. The line reads "root cfs_rq h_nr_runnable N > h_nr_queued M:
  runnable accounting leak (kernel)" (`sched_debug_runnable_leak`) with the
  excess in each copy, the root runnable_avg, nr_running and the tasks in
  state R. A scheduler kernel fault in the log during the test also FAILs.
- PASS: every judged CPU counts at most `h_nr_queued` runnable tasks in at
  least one copy; a CPU above it in one copy only is a logged transient.
- SKIP: not root, no debugfs or no `sched/debug`, no root cfs_rq prints
  `h_nr_runnable` (the field exists from 6.14 on), or no CPU printed it in
  both copies (SKIP only when nothing failed).

`Kernel/DCVS/Schedutil_Uclamp_Frequency_Validation` names the same leak
when an idle CPU of a policy holds its frequency up.

## Usage

```
cd Runner/suites/Kernel/Scheduler/Sched_CFS_Runnable_Accounting
./run.sh [--forks N]
```

Evidence (both sched/debug copies and their summaries) is saved under
`results/Sched_CFS_Runnable_Accounting/`.

## Kernel source

- `kernel/sched/fair.c`: `enqueue_task_fair`, `dequeue_task_fair` and the
  hierarchy walks that update `h_nr_queued` and `h_nr_runnable`
  (`enqueue_hierarchy`, `dequeue_hierarchy`), `set_delayed`,
  `clear_delayed`, `cpu_util_cfs_boost`.
- `kernel/sched/debug.c`: `print_cfs_rq`.
