# Sched_EAS_Toggle_Stability

Stability validation of EAS: repeated `sched_energy_aware` toggles with a
placement workload on each iteration, and file descriptor, memory and
kernel log health checks. Default build.

The suite runs ITERATIONS toggles, each with a two-task light workload. Every
iteration checks:

- the tunable write and readback
- that the workload produced samples
- that the capacities of the CPUs online before and after did not change
- that the file descriptor count did not grow

The per-iteration placement ratios are logged but not judged.

After the toggles, two final checks run with EAS=1, each judged against
LIGHT_GOAL on the expected CPUs, those of the perf domain the energy model
makes cheapest for a light task (`eas_em_domains`, see
Sched_EAS_Task_Placement_Validation):

- A light task (800 us busy, 16 ms sleep) runs for FINAL_SECONDS, the
  wakeups of the first 0.5 s not counted. Its `WF_TTWU` wakeups take
  `find_energy_efficient_cpu()` while the root domain is not overutilized.
- A light task pinned to the big CPUs for 200 ms is then allowed on every
  CPU for FINAL_SECONDS. `affine_move_task()` leaves the task on its big CPU
  when the affinity widens, so only `find_energy_efficient_cpu()` at its
  later wakeups moves it. A toggle sequence that left EAS placement off
  fails this check: without EAS, `select_idle_sibling()` keeps the idle big
  CPU.

The checks are SKIP without readable energy model costs in debugfs, or when
the expected CPUs include a maximum-capacity CPU and are not confirmed
below it within 4 energy snapshots 1 s apart (`eas_em_domains_observable`).

The client waits up to 10 s for a 0.5 s window with every CPU at most 0.80
busy, and records 0.1 s intervals in which a CPU went above that, because an
overutilized root domain bypasses EAS.
The first such wait of a suite run is up to 90 s instead, once, so a
suite started soon after boot lets a device probe that still holds a CPU
finish first; the console prints the time waited.
Every sample is timestamped. When the
run had busy intervals, only the samples outside them (from 0.1 s before to
0.5 s after each one) are judged, so a miss outside the busy time is still a
FAIL. This busy-time check is a heuristic for the overutilized flag, which
user space cannot read. With no idle window, or fewer than 20 samples
outside the busy intervals, the check is SKIP.

Kernel-held memory and the kernel log are checked last. A
`system_resource_snapshot` is taken before the toggles and after every
iteration (`resources.log`). Kernel-held memory (`kernel_kb`) must not grow
steadily by more than MEM_GROWTH_KB over the iterations
(`system_resource_trend_growth`): the median and the trimmed mean of its
per-iteration increments, scaled over the run, must not both exceed it, so
a one-time allocation or a step of another kernel user does not count.
With fewer than 2 increments the check is SKIP. File handles and
tasks are system-wide counters that any other process moves, so they are
logged only; the descriptors of the test shell are checked on every
iteration instead.

## Usage

```
./run.sh [--iterations N] [--workload-seconds N] [--final-seconds N] [--light-goal N] [--mem-growth-kb N] [--help]
```

Options:

| Option | YAML parameter | Default |
| --- | --- | --- |
| `--iterations` | ITERATIONS | 20 |
| `--workload-seconds` | WORKLOAD_SECONDS | 1 |
| `--final-seconds` | FINAL_SECONDS | 8 |
| `--light-goal` | LIGHT_GOAL | 0.60 |
| `--mem-growth-kb` | MEM_GROWTH_KB | 20480 |

## SKIP conditions

- `/proc/sys/kernel/sched_energy_aware` is absent, or reads empty because the
  kernel reports EAS not possible (`sched_energy_aware_handler()`)
- no energy model (no `/sys/kernel/debug/energy_model` entries and no
  `EM: created perf domain` in the kernel log)
- no readable `cpu_capacity`, or symmetric capacities
- python3 or a basic utility is missing
- the allowed CPU set (taskset or cpuset) has no maximum-capacity or no
  expected CPU; the SKIP line prints the set
- background load during the final placement check, as described above
- no readable energy model costs, or expected CPUs that include a
  maximum-capacity CPU in every energy snapshot (final checks only)

When the allowed CPU set stops the workload, the toggles end there and the
result is SKIP unless a check failed.

A failed tunable write or readback, a missed assertion or a scheduler or
energy model fault block in the kernel log of the run is a FAIL. An
unreadable kernel log is logged as "not run". The original
`sched_energy_aware` value is restored on exit, and a failed restore is a
FAIL. Needs root.
