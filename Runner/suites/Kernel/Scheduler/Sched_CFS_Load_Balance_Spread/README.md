# Sched_CFS_Load_Balance_Spread

Checks that the CFS load balancer spreads CPU-bound tasks that are stacked
on one CPU, and that every resulting migration is accounted by the kernel.

One round, run by `Runner/utils/sched_load_client.py spread`:

1. Wait (up to 10 s) for a 0.5 s window with every allowed CPU at most
   `--quiet-max` percent busy.
2. Fork `--tasks` CPU-bound tasks (default: allowed CPUs - 1, at least 2;
   more than the allowed CPUs is rejected as an invalid option) pinned to
   the start CPU and let them settle stacked there for 300 ms.
3. Record each task's CPU and `se.nr_migrations`, turn the private trace on
   and widen every task's affinity to all allowed CPUs (no forced move: the
   current CPU stays allowed, so only the load balancer can move them).
4. Sample every task's CPU (`/proc/<pid>/stat` field 39) every 50 ms. The
   measured window is the second half of `--duration-ms`. When the tasks
   reach distinct CPUs later than the midpoint, the window is instead the
   `--duration-ms` / 2 after that, and it opens at 1.5 x `--duration-ms`
   at the latest. So a round lasts up to twice `--duration-ms`, and a slow
   but progressing spread is still followed by a full window. Each task's
   runtime is read when the window opens and at the end.
5. SIGSTOP the tasks, read the final `se.nr_migrations`, turn the trace off,
   SIGKILL and reap them.

Rounds start from the first minimum-capacity CPU, the first
maximum-capacity CPU, then the first and last allowed CPU, in turn.

Assertions per round (target = min(tasks, CPUs) distinct CPUs):

- **Stacked**: all tasks ran on the start CPU before the widening
  (`sched_setaffinity()` honoured).
- **Spread**: the tasks reach `target` distinct CPUs, and before that no
  wait for one more distinct CPU (a new highest distinct-CPU count) lasts
  longer than `--stall-ms` (default 1000 ms). Idle, newly idle and nohz
  idle balancing in `sched_balance_rq()` pull runnable tasks off the
  stacked CPU. Only a pull by an idle CPU adds a distinct CPU, and each
  such pull is a separate balancing decision. The number of pulls in turn
  grows with the CPU count, the last-level cache domains and, on
  asymmetric SoCs, the moves between capacity classes, so the total time is
  reported as a KPI and the wait between pulls is judged. Never reaching
  the target within the round is a FAIL. In 99 LAVA rounds on 11 boards,
  the longest such wait was at most 553 ms (glymur, 18 CPUs in three LLCs;
  at most 453 ms elsewhere), apart from one glymur round that waited
  2664 ms. The total spread time ranged from 50 ms to 3.6 s.
- **Steady**: in the measured window at least `--steady-min` of the
  samples have the tasks on distinct CPUs.
- **Share**: every task got at least `--share-min` of a CPU (runtime from
  `/proc/<pid>/schedstat`) in the measured window.
- **nr_migrations**: the tasks' `se.nr_migrations` grew by at least
  `target - 1`.
- **Tracepoint**: the `sched_migrate_task` events of the tasks with
  `orig_cpu != dest_cpu` equal the `se.nr_migrations` growth exactly
  (`set_task_cpu()` emits the event and counts the migration when the CPU
  changes). Not compared when the trace buffer overran.
- **Load-balance counters**: `/proc/schedstat` (version 17) `lb_gained`,
  summed over every CPU and domain, grew by at least the tasks' migrations.
  The tasks never sleep, so each move is a load-balance pull
  (`detach_tasks()` or `detach_one_task()` for active balance, both counted
  in `lb_gained`). `kernel.sched_schedstats` is set to 1 for the test and
  restored (`sysfs_saved_write`).
- No workload task is left after the round, and no kernel fault attributed
  to the scheduler paths is logged (`sched_kernel_fault_check`).

KPI: per round and as count/min/median/max: total spread time, the longest
wait for one more distinct CPU, and the minimum CPU share. The console shows the round summary, each task's stacked and final
CPU, share, migrations, allowed CPUs and cgroup, the placement samples at
every change, the trace migrations and the schedstat deltas.

## Diagnostics (no verdict)

- The last-level cache groups (`sched_llc_map`, from the highest data or
  unified cache's `shared_cpu_list`), and the trace migrations before and
  in the measured window, split into cross-LLC and intra-LLC moves
  (`sched_trace_llc_moves`).
- With `CONFIG_SCHED_CACHE`, the `<debugfs>/sched/llc_balancing` settings.
  Cache-aware balancing gives each process a preferred LLC.
  `can_migrate_llc_task()` refuses a pull out of it while the source LLC
  "fits" (`overaggr_pct`, 75% on non-SMT) or is not `imb_pct` (20%) busier
  than the destination. On an asymmetric-capacity domain,
  `task_misfits_asym_cpu()` also refuses a pull of a task that fits its
  source CPU but not the destination. That check comes before the
  preferred-LLC one, so it applies to any task, including single-threaded
  ones without a preferred LLC: two CPU-bound tasks sharing a big CPU (util
  about 512) fit it, but not a CPU of capacity 553. `migrate_degrades_llc()`
  turns either refusal into `LBF_LLC_PINNED`, which does not count a
  balance failure, so neither the `cache_nice_tries` override nor active
  balance follows.

## A/B round with cache-aware balancing disabled

When a judged round fails the spread or steady check and cache-aware
balancing is enabled, one more round runs from the same start CPU with
`llc_balancing/enabled` 0 (`sysfs_saved_write`). The setting is then
written back, and restored on exit as well. The console shows both rounds'
numbers side by side (total spread time, longest wait with where it
started, steady ratio, minimum share, other tasks' CPU use), the A/B
round's samples and its cross-LLC moves. The result stays FAIL. When the
A/B round meets the spread and steady checks, the verdict line reads
"spread recovered with cache-aware balancing disabled (one A/B round),
consistent with it holding the tasks", followed by those numbers. One
round cannot exclude an intermittent stall, so this names a likely cause,
not a proven one. When it
fails too, the log says cache-aware balancing does not explain the
failure. With other load in the A/B round it is inconclusive.

## Capacity fit is not part of the target

On asymmetric SoCs the target stays one task per CPU. Whether a task fits
a CPU (`util_fits_cpu()`, 25% headroom) depends on its utilization at that
moment, and that changes with the placement under test. A CPU-bound task
alone on a CPU fits no CPU, while two sharing a big CPU fit it but not a
small one. No fixed set of fitting CPUs follows from `cpu_capacity` and the
sampled utilization, so the suite does not shrink the target. It logs this
when the capacity classes differ, and relies on the A/B round to show the
fit-based refusals.

## Not judged (no FAIL)

- A round without a quiet window, or whose spread stalled while other
  tasks used more than 0.5 CPUs worth of time, is retried (up to twice
  `--iterations` attempts).
- A round is retried when a task ended with a `Cpus_allowed_list` that
  lacks a test CPU, because another agent (a cpuset written by a resource
  manager, or an affinity change) narrowed it. Tasks that ended in another
  cgroup than the test shell are reported with a warning.
- The steady and share checks are not judged when other tasks used more
  than 0.5 CPUs in the measured window.
- The tracepoint and counter cross-checks are skipped, with a warning, when
  tracefs, root, `/proc/schedstat` version 17 or `sched_schedstats` is
  unavailable.
- A reading the client could not take is reported as unavailable with its
  source, not as a numeric FAIL: the task runtime (`/proc/<pid>/schedstat`)
  skips the share check, `se.nr_migrations` (`/proc/<pid>/sched`) skips the
  three accounting checks. Either ends the run as SKIP (FAIL when a check
  failed), because the round's coverage is incomplete.

## Results

- SKIP: python3 missing, fewer than two allowed CPUs, no round could be
  judged, or a reading was unavailable (SKIP only when no check failed).
- FAIL: any assertion above failed in a judged round, the workload client
  failed, or `--tasks` exceeds the allowed CPUs.
- PASS: every judged round passed.

## Usage

Standalone on the target, as root (same assertions as under LAVA):

```
cd Runner/suites/Kernel/Scheduler/Sched_CFS_Load_Balance_Spread
./run.sh [--iterations N] [--tasks N] [--duration-ms MS] [--stall-ms MS]
         [--share-min R] [--steady-min R] [--quiet-max PCT]
```

CPUs are `Cpus_allowed_list` of the shell intersected with the online mask,
without `isolated` CPUs (`cpu_allowed_online_list`). Evidence:
`results/Sched_CFS_Load_Balance_Spread/run-*/`.

## Kernel source

`kernel/sched/fair.c` (`sched_balance_rq`, `calculate_imbalance`,
`detach_tasks`, `detach_one_task`, `active_load_balance_cpu_stop`,
`get_sd_balance_interval`, `can_migrate_task`, `migrate_degrades_llc`,
`can_migrate_llc_task`, `task_misfits_asym_cpu`, `util_fits_cpu`),
`kernel/sched/topology.c` (`sd_init`),
`kernel/sched/core.c` (`set_task_cpu`, `sched_schedstats`),
`kernel/sched/stats.c` (`/proc/schedstat` version 17),
`include/trace/events/sched.h` (`sched_migrate_task`).
