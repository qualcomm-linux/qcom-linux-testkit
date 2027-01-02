# Sched_EAS_Tunable_Validation

Functional validation of the sched_energy_aware tunable ABI: default, 0/1 write and readback, invalid writes, toggle cycling with capacity and energy model cross-check, restore. Default build.

Nine cases: readable value, default (EXPECT_DEFAULT), write 0 and 1 with readback, idempotent write, invalid writes (2, -1, abc) rejected without change, CYCLES toggle cycles with capacity and energy model cross-check, restore, kernel log. The capacity cross-check compares the CPUs online before and after each write, so a CPU taken offline by another component is not a capacity change.

## Usage

```
./run.sh [--cycles N] [--expect-default 0|1] [--help]
```

Options:

| Option | YAML parameter | Default |
| --- | --- | --- |
| `--cycles` | CYCLES | 10 |
| `--expect-default` | EXPECT_DEFAULT | 1 (0 or 1) |

## SKIP conditions

- `/proc/sys/kernel/sched_energy_aware` is absent, or reads empty because the
  kernel reports EAS not possible (`sched_energy_aware_handler()`)
- no energy model (no `/sys/kernel/debug/energy_model` entries and no
  `EM: created perf domain` in the kernel log)
- no readable `cpu_capacity`, or symmetric capacities
- a basic utility (awk, sed, grep, tr or wc) is missing

A failed tunable write or readback, a missed assertion or a scheduler or
energy model fault block in the kernel log of the run is a FAIL. An
unreadable kernel log is logged as "not run". The original
`sched_energy_aware` value is restored on exit, and a failed restore is a
FAIL. Needs root.
