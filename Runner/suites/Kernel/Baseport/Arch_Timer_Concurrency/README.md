# Arch_Timer_Concurrency

One pinned `sleep` per online CPU (up to `--max-workers`) is started together,
every PID is waited for (bounded), and each worker must show an advancing arch
timer IRQ count on its CPU and an elapsed time within tolerance. The workers'
start and end times must overlap: the latest start comes before the earliest
end, so every CPU had its own timer armed at the same time. Repeated under
per-CPU busy loops (`--bg-load 1`), which end by themselves after the round.

Usage: `./run.sh [--sleep-seconds N] [--tolerance-cs N] [--max-workers N] [--bg-load 0|1]`

The `SLEEP_SECONDS`, `SLEEP_TOLERANCE_CS`, `MAX_WORKERS`, `BG_LOAD` and
`ARCH_TIMER_PROC_INTR` environment variables are no longer read; use the
options above.

SKIP: taskset missing, one online CPU, kernel log inaccessible.
FAIL: missing arch timer IRQ line, stalled IRQ, bad elapsed time, no overlap.
Evidence is under `results/Arch_Timer_Concurrency/run-*/`.
