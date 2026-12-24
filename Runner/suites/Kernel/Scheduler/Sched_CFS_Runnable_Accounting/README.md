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
3. copies sched/debug again right after the workload, and once more one
   second later; a CPU above `h_nr_queued` in that later copy only (or not
   printed right after the workload) is read in a fourth copy one second
   after it.

With the leak the count only grows, so a leak the workload caused shows in
the copies after it only. The verdict uses the two copies after the
workload; the copy before it is context. sched/debug reads the counters
without the run queue lock, so one copy can catch a transient; an excess
that first shows in the later copy is kept as a leak that began between the
copies when the fourth copy still shows it. A CPU is
judged when its root cfs_rq printed `h_nr_runnable` in both copies after the
workload (an idle root cfs_rq whose signals have decayed leaves the leaf
list and is not printed), or when it was not printed right after the
workload but is above `h_nr_queued` one second later: it is then judged on
the later and the fourth copies. The "not judged" line names the excess of
both copies.

## Results

- FAIL: a CPU's root cfs_rq has `h_nr_runnable` above `h_nr_queued` in both
  copies after the workload, whatever the copy before it showed, or in the
  copies one and two seconds after it. The line reads "root cfs_rq h_nr_runnable N > h_nr_queued M:
  runnable accounting leak (kernel)" (`sched_debug_runnable_leak`) with the
  excess in each copy, the root runnable_avg, nr_running and the tasks in
  state R. A scheduler kernel fault in the log during the test also FAILs.
- PASS: every judged CPU counts at most `h_nr_queued` runnable tasks in at
  least one of the copies after the workload; a CPU above it right after the
  workload only, one second after it only (gone in the fourth copy), or in
  the copy before the workload only, is a logged transient.
- SKIP: not root, no debugfs or no `sched/debug`, no root cfs_rq prints
  `h_nr_runnable` (the field exists from 6.14 on), or no CPU printed it in
  both copies after the workload (SKIP only when nothing failed).

`Kernel/DCVS/Schedutil_Uclamp_Frequency_Validation` names the same leak
when an idle CPU of a policy holds its frequency up.

## Usage

```
cd Runner/suites/Kernel/Scheduler/Sched_CFS_Runnable_Accounting
./run.sh [--forks N]
```

Evidence (the three or four sched/debug copies and their summaries) is saved under
`results/Sched_CFS_Runnable_Accounting/`.

## Kernel source

- `kernel/sched/fair.c`: `enqueue_task_fair`, `dequeue_task_fair` and the
  hierarchy walks that update `h_nr_queued` and `h_nr_runnable`
  (`enqueue_hierarchy`, `dequeue_hierarchy`), `set_delayed`,
  `clear_delayed`, `cpu_util_cfs_boost`.
- `kernel/sched/debug.c`: `print_cfs_rq`.
