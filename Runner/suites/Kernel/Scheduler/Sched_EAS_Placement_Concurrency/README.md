# Sched_EAS_Placement_Concurrency

Concurrency validation of EAS placement with `sched_energy_aware=1`. Default
build. Needs a registered energy model and asymmetric `cpu_capacity`.

The suite runs two scenarios:

1. **Light tasks only.** One client starts one light task per expected CPU,
   or `--light-workers`. Each task runs 800 us and sleeps 16 ms. Every
   worker's share of wakeups on the expected CPUs must be at least
   LIGHT_MIN. The expected CPUs are those of the perf domain the energy model
   makes cheapest for a light task (`eas_em_domains`, see
   Sched_EAS_Task_Placement_Validation): `find_energy_efficient_cpu()` moves
   each wakeup there while the root domain is not overutilized.
   `eas_em_domains` derives the state of every domain from the per-CPU
   utilization plus one light task (1 to 64). With at most one task per expected
   CPU, each task adds only its own small utilization to a CPU there. More
   tasks stack on one CPU and move the domain's busiest CPU
   (`eenv_pd_max_util()`) to a higher state whose cost was not compared, so
   another domain may then be cheaper, and an explicit `--light-workers`
   above the expected CPU count is reported, not judged. The wakeups of the
   first 0.5 s are not counted, while the initial utilization of the forks
   decays.
2. **Light and heavy tasks together.** A light client and a heavy client
   start together. `--heavy-workers` is at most the number of big CPUs. Every
   heavy worker's big-CPU ratio, after RAMP, must be at least HEAVY_MIN.
   The heavy tasks need the big CPUs to themselves, so the clients start
   only after a 0.5 s window with every CPU at most 0.80 busy (up to 10 s
   of waiting, up to 90 s for the first wait of the run so that a device
   probe still holding a CPU after boot finishes first). After RAMP the heavy client also measures the threads
   outside the suite's session on the maximum-capacity CPUs. A big CPU on
   which they ran for more than the foreign threshold is not free. The
   threshold is the share from which a heavy task's rest of a big CPU
   fits the next smaller capacity after the 80% margin of
   `util_fits_cpu()`: 1 - next / (1.25 * max), with max and next taken
   from the allowed CPUs and at least 0.20 (0.31 on rb3gen2, 0.57 on
   glymur-crd). The client option `eas_workload.py --foreign-max` sets it
   (0 < x <= 1, 1 never excuses a miss). With F free big CPUs, up to
   HEAVY_WORKERS - F misses are not judged, and only when a heavy task ran
   on every free big CPU for at least HEAVY_MIN of its samples. Otherwise
   the misses are a FAIL. The threads are named with pid, comm, policy, their
   share of that CPU and of all CPUs, and the scan cost is printed.

The tunable must stay 1 throughout.

In scenario 2, the light ratios are KPI lines only. A 100% busy task pushes
its CPU above 80% of its capacity, so `cpu_overutilized()`
(`kernel/sched/fair.c`) marks the root domain overutilized. While it is
overutilized, `select_task_rq_fair()` does not call
`find_energy_efficient_cpu()`. Light wakeups then take the
`select_idle_sibling()` / `select_idle_capacity()` path, which may pick any
idle CPU that fits, big ones included. In the earlier LAVA runs, these light
ratios ranged from 0.00 to 1.00 per worker on glymur, iq-8275 and qcs8300,
while rb3gen2 stayed near 1.00. The heavy tasks still reach the big CPUs
through misfit load balancing.

Scenario 1 needs a root domain that is not overutilized. The client waits up
to 10 s for a 0.5 s window with every CPU at most 0.80 busy, then records
0.1 s intervals in which a CPU went above that. Every sample is timestamped.
When the run had busy intervals, only the samples outside them (from 0.1 s
before to 0.5 s after each one) are judged, so a miss outside the busy time
is still a FAIL. This busy-time check is a heuristic for the overutilized
flag, which user space cannot read. Each
worker is judged on its own samples outside the busy intervals
(`worker<N>_clean_expect_ratio`). When no idle window appears, or a worker
has fewer than 20 samples outside the busy intervals and no worker misses,
the scenario is SKIP with the busy CPUs named. Scenario 1 is also SKIP
without readable energy model costs in debugfs, or when the expected CPUs
include a maximum-capacity CPU and are not confirmed below it within 4
energy snapshots 1 s apart (`eas_em_domains_observable`).

## Usage

```
./run.sh [--duration N] [--ramp N] [--light-workers N] [--heavy-workers N] [--light-min N] [--heavy-min N] [--help]
```

Options:

| Option | YAML parameter | Default |
| --- | --- | --- |
| `--duration` | DURATION | 8 |
| `--ramp` | RAMP | 2 |
| `--light-workers` | LIGHT_WORKERS | null: one per expected CPU (`nproc` when unknown) |
| `--heavy-workers` | HEAVY_WORKERS | null: half of the maximum-capacity CPUs, at least 1 |
| `--light-min` | LIGHT_MIN | 0.50 |
| `--heavy-min` | HEAVY_MIN | 0.60 |

## SKIP conditions

- `/proc/sys/kernel/sched_energy_aware` is absent, or reads empty because the
  kernel reports EAS not possible (`sched_energy_aware_handler()`)
- no energy model (no `/sys/kernel/debug/energy_model` entries and no
  `EM: created perf domain` in the kernel log)
- no readable `cpu_capacity`, or symmetric capacities
- python3 or a basic utility is missing
- the allowed CPU set (taskset or cpuset) has no maximum-capacity or no
  expected CPU; the SKIP line prints the set
- background load during the light-only scenario, as described above
- a CPU busy before scenario 2, or a heavy miss while foreign threads took
  the big CPUs, as described above (scenario 2 only)
- no readable energy model costs, expected CPUs that include a
  maximum-capacity CPU in every energy snapshot, or more light tasks than
  expected CPUs (light-only scenario only)

A failed tunable write or readback, a missed assertion or a scheduler or
energy model fault block in the kernel log of the run is a FAIL. An
unreadable kernel log is logged as "not run". The original
`sched_energy_aware` value is restored on exit, and a failed restore is a
FAIL. Needs root.
