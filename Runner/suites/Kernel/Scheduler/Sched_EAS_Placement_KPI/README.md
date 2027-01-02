# Sched_EAS_Placement_KPI

KPI measurement of EAS placement with `sched_energy_aware` set to 1 and then
0. Default build.

Each state gets one warm-up and SAMPLES samples. Each sample measures:

- the share of a light task's wakeups (800 us busy, 16 ms sleep) on the
  expected CPUs (`light_expect_ratio`), those of the perf domain the energy
  model makes cheapest for it (`eas_em_domains`, see
  Sched_EAS_Task_Placement_Validation), and its little-CPU ratio. The
  wakeups of the first 0.5 s are not counted.
- the big-CPU ratio of a 100% busy task after RAMP
- cross-cluster migrations of both tasks
- `widen_expect_ratio`: a light task is pinned to the big CPUs for 200 ms,
  then allowed on every CPU. This is its expected-CPU ratio over the next 2 s.
  It is the EAS=1 against EAS=0 discriminator. `affine_move_task()` leaves
  the task on its big CPU when the affinity widens. With EAS=1,
  `find_energy_efficient_cpu()` moves it at the next wakeups. With EAS=0,
  `select_idle_sibling()` usually keeps the idle previous CPU, but may pick
  another idle CPU that fits when the previous one is busy at a wakeup.
- with EAS=1 only, a newly forked light task: the capacity of its fork CPU
  and the time to its first expected CPU (`newtask_first_expect_ms`).
  Mainline EAS does not place a task at fork. `wake_up_new_task()` uses
  `WF_FORK`, which takes `sched_balance_find_dst_cpu()` and not
  `find_energy_efficient_cpu()`. The task reaches an expected CPU at a
  later wakeup, once PELT has decayed the initial utilization from
  `post_init_entity_util_avg()`.

The suite prints median, minimum and maximum, and writes `kpi.csv` and
`summary.csv` under results.

The goals LIGHT_GOAL, WIDEN_GOAL and HEAVY_GOAL apply to the EAS=1 medians
and are optional. Without them, the suite passes when every measurement is
valid: the CI YAML leaves them unset, so its LAVA run reports the values
without judging them, and the placement assertions are in
Sched_EAS_Task_Placement_Validation and Sched_Misfit_Migration_Validation. The client waits up to 10 s for a 0.5 s window with every CPU at most
0.80 busy before every light, heavy, widen and new-task run, because an
overutilized root domain bypasses EAS.
The first such wait of a suite run is up to 90 s instead, once, so a
suite started soon after boot lets a device probe that still holds a CPU
finish first; the console prints the time waited. A heavy run during which threads
outside the suite's session ran on every maximum-capacity CPU for more than
the foreign threshold (see Sched_EAS_Placement_Concurrency, 0.31 on rb3gen2)
is not kept either, whatever its big ratio, and the threads are named by
pid, comm, policy and share. A sample in which one run found no idle window,
or whose heavy run was not kept, is discarded and retried, up to SAMPLES
extra attempts per state, and the warm-up is not repeated. When fewer than
SAMPLES samples could run, the result is SKIP unless a check failed.
LIGHT_GOAL and WIDEN_GOAL apply to the medians of the EAS=1 expected-CPU
ratios judged as in Sched_EAS_Task_Placement_Validation: after 0.1 s
intervals with a CPU above 0.80 busy, only the samples outside them count
(`light_expect_judged` and `widen_expect_judged` in `kpi.csv`), and a sample
with fewer than 20 of them is left out. Without readable energy model costs
in debugfs, or when the expected CPUs include a maximum-capacity CPU and are
not confirmed below it within 4 energy snapshots 1 s apart
(`eas_em_domains_observable`), the expected-CPU ratios use the
minimum-capacity CPUs, the light and widen goals are not judged and the
result is SKIP unless another check failed.

## Usage

```
./run.sh [--samples N] [--duration N] [--ramp N] [--light-goal R] [--heavy-goal R] [--widen-goal R] [--help]
```

Options:

| Option | YAML parameter | Default |
| --- | --- | --- |
| `--samples` | SAMPLES | 5 |
| `--duration` | DURATION | 6 |
| `--ramp` | RAMP | 2 |
| `--light-goal` | LIGHT_GOAL | none (null) |
| `--heavy-goal` | HEAVY_GOAL | none (null) |
| `--widen-goal` | WIDEN_GOAL | none (null) |

## SKIP conditions

- `/proc/sys/kernel/sched_energy_aware` is absent, or reads empty because the
  kernel reports EAS not possible (`sched_energy_aware_handler()`)
- no energy model (no `/sys/kernel/debug/energy_model` entries and no
  `EM: created perf domain` in the kernel log)
- no readable `cpu_capacity`, or symmetric capacities
- python3 or a basic utility is missing
- the allowed CPU set (taskset or cpuset) has no maximum-capacity or no
  expected CPU, the SKIP line prints the set
- fewer than SAMPLES samples per state could run, because of background load
- LIGHT_GOAL or WIDEN_GOAL is given and the energy model costs are
  unreadable, or the expected CPUs include a maximum-capacity CPU in every
  energy snapshot

A failed tunable write or readback, a missed goal or a scheduler or energy
model fault block in the kernel log of the run is a FAIL. The original
`sched_energy_aware` value is restored on exit, and a failed restore is a
FAIL. Needs root.
