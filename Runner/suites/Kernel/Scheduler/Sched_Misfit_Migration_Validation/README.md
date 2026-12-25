# Sched_Misfit_Migration_Validation

Functional validation of misfit migration on asymmetric CPU capacity.
Default build. Needs asymmetric `cpu_capacity` and python3. Does not need an
energy model: misfit migration is capacity-aware scheduling and holds with
or without EAS.

The placement client (`Runner/utils/eas_workload.py`, heavy mode) runs a
100% busy task and samples its CPU with `sched_getcpu()` every 2 ms, so
tracefs is not needed.

## What the kernel guarantees

In `kernel/sched/fair.c`:

- A task fits a CPU only when its utilization stays below about 80% of the
  CPU's capacity (`task_fits_cpu()`, `util_fits_cpu()`). A 100% busy task
  does not fit any CPU below the maximum capacity.
- At every tick `update_misfit_status()` marks such a task misfit on its
  runqueue, and load balancing on a CPU of higher capacity treats the group
  as `group_misfit_task` and pulls the task.
- The pull needs a destination whose capacity is more than about 5% above
  the source (`capacity_greater()`, `cap * 1024 > other * 1078`). When the
  maximum capacity is not that much above the next one, the result is SKIP.

## What is asserted

Each iteration runs, with `sched_energy_aware=1` and then `0` when the
tunable is readable (otherwise in the current state only):

1. **heavy_free.** A 100% busy task starts wherever the fork puts it. After
   RAMP seconds, the share of its samples on maximum-capacity CPUs must be
   at least HEAVY_GOAL.
2. **heavy_pinned.** A 100% busy task is pinned to the minimum-capacity CPUs
   for PIN_MS, then allowed on every CPU. `affine_move_task()` leaves it on
   its small CPU, so only misfit load balancing can move it. It must reach a
   maximum-capacity CPU (`first_big_ms`, printed as a KPI), and after RAMP
   seconds the share of its samples there must be at least HEAVY_GOAL.

Every heavy run first waits up to 10 s for a 0.5 s window with every CPU at
most BUSY_MAX busy, because a busy big CPU can keep the task away.
The first such wait of a suite run is up to 90 s instead, once, so a
suite started soon after boot lets a device probe that still holds a CPU
finish first; the console prints the time waited. After
RAMP the client also measures the threads outside the suite's session on the
maximum-capacity CPUs, and a miss while they ran on every one of those CPUs
for more than the foreign threshold (the share from which the task left the
rest of a big CPU fits the next smaller capacity, `1 - next / (1.25 * max)`
over the allowed CPUs, at least 0.20) is not judged, with the threads named
by pid, comm, policy and share. An iteration without an idle window or with
such a miss is not judged and is retried, up to ITERATIONS extra attempts.
Every judged iteration is recorded, and one miss is a FAIL. The suite passes
when every judged iteration held and at least a majority of ITERATIONS was
judged.

In the earlier LAVA runs on five asymmetric boards the unpinned heavy task's
big-CPU ratio was 1.00 in all 30 runs, with and without EAS.

## Usage

```
./run.sh [--iterations N] [--duration S] [--ramp S] [--pin-ms MS]
         [--heavy-goal R] [--busy-max R] [--help]
```

| Option | YAML parameter | Default |
| --- | --- | --- |
| `--iterations` | ITERATIONS | 3 |
| `--duration` | DURATION | 6 |
| `--ramp` | RAMP | 2 |
| `--pin-ms` | PIN_MS | 500 |
| `--heavy-goal` | HEAVY_GOAL | 0.80 |
| `--busy-max` | BUSY_MAX | 0.80 |

## SKIP conditions

- no readable `cpu_capacity`, or symmetric capacities
- the maximum capacity is not more than 5% above the next one
- python3 or a basic utility is missing
- the allowed CPU set (taskset or cpuset) has no maximum-capacity or no
  minimum-capacity CPU, the SKIP line prints the set
- no idle window before the heavy runs, or a heavy miss under foreign
  threads on the big CPUs, in a majority of the iterations

A failed tunable write or readback, a missed assertion in any judged
iteration, a client error such as a refused affinity change, or a scheduler
fault block in the kernel log of the run (EAS-KERNEL-FAULT) is a FAIL. An
unreadable kernel log is logged as "not run". The original
`sched_energy_aware` value is restored on exit, and a failed restore is a
FAIL. Needs root.
