# Lock_Torture_Stability

Runs `--iterations` cycles of `--iter-seconds`, rotating over `--types`.
Each cycle must pass the same checks as Lock_Torture_Validation and the module
must be gone after `rmmod`. The first failing cycle stops the loop. After the
run the scheduling-entity count may not grow by more than `--task-growth`
(torture kthreads leaked) and, with at least 3 cycles, the kernel-held memory
trend (`system_resource_trend_growth kernel_kb`) must stay within
`--mem-growth-kb`; MemAvailable is only logged. The per-cycle table is
`results/Lock_Torture_Stability/run-*/iterations.txt`.

SKIP: as Lock_Torture_Validation. Build: default image.

## Parameters

| Option | YAML param | Default |
|---|---|---|
| `--iterations` | `ITERATIONS` | `6` |
| `--iter-seconds` | `ITER_SECONDS` | `10` |
| `--stat-interval` | `STAT_INTERVAL` | `3` |
| `--types` | `TYPES` | `spin_lock spin_lock_irq rw_lock mutex_lock` |
| `--writers` | `WRITERS` | `auto` |
| `--mem-growth-kb` | `MEM_GROWTH_KB` | `10240` |
| `--task-growth` | `TASK_GROWTH` | `64` |

## Standalone usage

Copy the repository to the target and run as root:
`cd Runner/suites/Kernel/Stress/Lock_Torture_Stability && ./run.sh [options]`. No LAVA, network or
controller is needed; the verdict is written to `Lock_Torture_Stability.res` and the same lines
are printed to stdout. The options map one to one to the YAML params above.
Evidence is under `results/Lock_Torture_Stability/run-*/`.
