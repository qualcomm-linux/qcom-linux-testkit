# Sched_EAS_Task_Placement_Validation

Functional validation of Energy Aware Scheduling (EAS) wakeup placement with
`sched_energy_aware=1`. Default build. Needs a registered energy model and
asymmetric `cpu_capacity`.

The placement client (`Runner/utils/eas_workload.py`) reads the CPU of every
activation with `sched_getcpu()`, so tracefs is not needed. The light task
runs 800 us and sleeps 16 ms, about 5% utilization.

Misfit migration of a heavy task is a separate behaviour, which also holds
without EAS, and is validated by Sched_Misfit_Migration_Validation. Fork
placement, the EAS=0 ratios and migration counts are measured by
Sched_EAS_Placement_KPI.

## What EAS guarantees

These are the decisions in `kernel/sched/fair.c` the assertions rest on:

- `select_task_rq_fair()` calls `find_energy_efficient_cpu()` only for
  `WF_TTWU` wakeups, and only while `is_rd_overutilized()` is false. A fork
  (`WF_FORK`) takes `sched_balance_find_dst_cpu()`, which picks the idlest
  group and CPU without the energy model.
- `find_energy_efficient_cpu()` takes, per perf domain, the CPU with the
  most spare capacity that the task fits (`util_fits_cpu()`), compares their
  energy estimates (`compute_energy()`, `em_cpu_energy()`) with `prev_cpu`,
  and moves the task only to a strictly cheaper CPU.
- `em_cpu_energy()` estimates a domain as the cost of one performance state
  times its utilization. The state is the one `em_pd_get_efficient_state()`
  picks for the domain's `max_util` (`eenv_pd_max_util()`): the boosted
  `cpu_util()` of its busiest CPU, `max(util_avg, runnable_avg, util_est)`
  plus the task, with the 25% DVFS headroom of `sugov_effective_cpu_perf()`.
  A light task's wakeups go to the domain with the lowest cost at that state.
- The root domain is overutilized while a CPU's `cpu_util_cfs()` does not fit
  its capacity (`cpu_overutilized()`, `check_update_overutilized_status()`),
  and EAS is then bypassed.

## Expected CPUs

`eas_em_domains` (`Runner/utils/lib_eas.sh`) reads every CPU perf domain
under `/sys/kernel/debug/energy_model` (its `cpus`, `flags` and per-state
`performance`, `frequency`, `cost` and `inefficient`) and the root cfs_rq of
every CPU in `/sys/kernel/debug/sched/debug` (`util_avg`, `runnable_avg`,
`util_est`, `h_nr_runnable`, `h_nr_queued`). It estimates the energy the
light task adds to each domain the way `find_energy_efficient_cpu()` compares
them: `cost(with) * (busy + task) - cost(base) * busy`, where `busy` is the
sum of `max(util_avg, util_est)` of the domain's CPUs. The base state is the
one for the busiest CPU's boosted utilization, the "with" state the one after
the task is added to the CPU with the most spare capacity. Each state is the
first one covering the utilization plus the 25% headroom, capped at the
capacity `scaling_max_freq` allows, skipping inefficient states when the
domain has `EM_PERF_DOMAIN_SKIP_INEFFICIENCIES`. The task's own utilization
depends on the CPU and frequency it runs at: at most 64 (about 5% of a 1024
CPU at its highest frequency), less on a small or slow CPU. So every task
utilization from 1 to 64 is evaluated, and the online CPUs of every domain
whose added energy is within 10% of the lowest at one of them are the
expected CPUs. The note gives the cost range of each domain and the task
utilization range that made each expected domain expected.

This is an estimate from one snapshot, not the kernel's computation. It
leaves out the rt, dl and irq terms of `effective_cpu_util()` and the
hardware pressure on the capacity, compares the domains without the
`prev_cpu` handling, and utilization moves between the snapshot and the run.
Where two domains' estimates cross inside the 1 to 64 range both are
expected, so a light task on either passes. Runnable RT and deadline tasks in
`sched/debug` are logged and named in the note. Both tables are printed
(EAS-SCHED-CFS, EAS-ENERGY-MODEL) and kept in `sched-cfs.txt` and
`energy-model.txt`. An unmounted debugfs is mounted for the read and
unmounted on exit.

A CPU with `h_nr_runnable` above `h_nr_queued` has inflated runnable
accounting, a kernel defect: kernels without 029fd68a2633 ("sched/fair: Fix
h_nr_runnable leak in dequeue_hierarchy()") leak `h_nr_runnable`, so
`runnable_avg` grows to the capacity and every domain is estimated at its
highest state. That `runnable_avg` is not counted, so the expectation stays
the one of a correct kernel, and the defect is named in the log and in every
placement FAIL. When the inflated value makes another domain the cheapest on
that kernel, the FAIL names those CPUs too. A miss is never turned into a
SKIP. Without a readable scheduler debug file the CPUs are taken as idle.

A snapshot also sees the suite's own short-lived processes: a forked task
starts with up to half the spare capacity of its CPU, all of it on an idle
CPU (`post_init_entity_util_avg()`), which can raise a small domain's state
so a big domain looks cheapest. When the expected CPUs include a
maximum-capacity CPU, the snapshot is taken again, up to 4 snapshots 1 s
apart. Expected CPUs all below the maximum capacity are then used only when
the next snapshot expects the same CPUs, so a load that pauses for one
snapshot does not set the expectation. Every snapshot is printed, and the
earlier tables are kept as `energy-model.<n>.txt` and `sched-cfs.<n>.txt`.

Without readable costs, or when the snapshots do not confirm expected CPUs
below the maximum capacity (one perf domain for all CPUs, or a big domain
that is cheaper for a light task), placement by capacity cannot be judged
and the result is SKIP unless a check failed. The SKIP line then gives the
task utilization bands, up to the most a domain below the maximum capacity
fits, in which only such domains are cheapest, or says there are none. No
band outside the light task's is judged: the light task is only known to
add 1 to 64, and a duty-cycled task's utilization scales with the capacity
and frequency of the CPU it runs on.

## What is asserted

Each iteration runs these checks with `sched_energy_aware=1`:

1. **light_ratio.** A light task runs for DURATION seconds. The wakeups of
   the first 0.5 s are not counted, while the initial utilization
   `post_init_entity_util_avg()` gives a new task decays. The share of the
   other wakeups on the expected CPUs must be at least LIGHT_GOAL.
2. **widen_move.** A light task is pinned to the big CPUs for SETTLE_MS, then
   allowed on every CPU. `affine_move_task()` (`kernel/sched/core.c`) leaves
   it on its big CPU, so `find_energy_efficient_cpu()` at its next wakeups is
   what moves it. The share of its wakeups on the expected CPUs in the next
   WINDOW_MS must be at least WIDEN_GOAL. This is the check a kernel without
   EAS placement does not pass: without EAS, `select_idle_sibling()` keeps
   the idle `prev_cpu` the task fits (`asym_fits_cpu()`), so the widened
   task stays on the big CPUs. light_ratio alone does not show that, because
   the fork path often starts the task on an idle little CPU, where the
   EAS=0 path keeps it too.

Every judged iteration is recorded, and one miss makes the suite FAIL. An
iteration that background load kept from being judged is retried, up to
ITERATIONS extra attempts. The suite passes when every judged iteration
held and at least a majority of ITERATIONS was judged. Otherwise the result
is SKIP, or FAIL when another check failed.

The light and widen ratios, the per-CPU counts and the time and wakeups to
the first expected CPU after the affinity change are printed as KPI lines.

## Background load

`rd->overutilized` is not visible from user space: there is no debugfs file,
and `sched_overutilized_tp` is a bare tracepoint without a trace event. The
per-CPU busy time from `/proc/stat` stands in for it, as a heuristic.
Frequency-invariant utilization is at most the busy fraction times the
capacity, so a CPU at or below BUSY_MAX (0.80) busy over an interval does not
overutilize the root domain for long. `util_est` and a burst split across two
intervals can still set the flag briefly, and the flag clears only at the
next root-domain load balance, hence the margins below.

Before each light and widen run, the client waits up to 10 s for a 0.5 s
window with every CPU at most BUSY_MAX busy.
The first such wait of a suite run is up to 90 s instead, once, so a
suite started soon after boot lets a device probe that still holds a CPU
finish first; the console prints the time waited. During the run it records
0.1 s intervals in which a CPU went above it. When the run had busy
intervals, the samples from 0.1 s before to 0.5 s after each one are left
out and the rest (`clean_*` keys) are judged, so a miss outside the busy
time is still a FAIL. An iteration with no idle window, or with fewer than
20 samples outside the busy intervals, is not judged.

## Defaults

In the earlier LAVA runs on five asymmetric boards the EAS=1 light task's
little-CPU ratio was 0.99 to 1.00, with its per-CPU counts on the
minimum-capacity CPUs. With EAS=0 the same task gave 0.15 to 1.00, following
its fork CPU. Those runs did not print the energy model tables, so the first
run of this version confirms the expected domain on each board. The 0.60
goals leave room for an occasional wakeup elsewhere and still fail a kernel
that keeps a light task off the cheapest domain or never moves the widened
task.

## Usage

```
./run.sh [--iterations N] [--duration S] [--light-goal R] [--window-ms MS]
         [--settle-ms MS] [--widen-goal R] [--busy-max R] [--help]
```

| Option | YAML parameter | Default |
| --- | --- | --- |
| `--iterations` | ITERATIONS | 3 |
| `--duration` | DURATION | 8 |
| `--light-goal` | LIGHT_GOAL | 0.60 |
| `--window-ms` | WINDOW_MS | 2000 |
| `--settle-ms` | SETTLE_MS | 200 |
| `--widen-goal` | WIDEN_GOAL | 0.60 |
| `--busy-max` | BUSY_MAX | 0.80 |

## SKIP conditions

- `/proc/sys/kernel/sched_energy_aware` is absent, or reads empty because the
  kernel reports EAS not possible (`sched_energy_aware_handler()`)
- no energy model (no `/sys/kernel/debug/energy_model` entries and no
  `EM: created perf domain` in the kernel log)
- no readable `cpu_capacity`, or symmetric capacities
- python3 or a basic utility is missing
- the allowed CPU set (taskset or cpuset) has no maximum-capacity or no
  expected CPU, the SKIP line prints the set
- no readable energy model costs, or expected CPUs that include a
  maximum-capacity CPU and are not confirmed below it within 4 energy
  snapshots 1 s apart
- background load kept a majority of the iterations from being judged

These are FAIL:

- a failed tunable write or readback
- a missed assertion in any judged iteration, outside any busy interval
- a client error, for example a refused affinity change
- a scheduler or energy model fault block in the kernel log of the run
  (printed as EAS-KERNEL-FAULT). When the kernel log is unreadable this check
  is logged as not run.

The original `sched_energy_aware` value is restored on exit, and a failed
restore is a FAIL. Needs root.
