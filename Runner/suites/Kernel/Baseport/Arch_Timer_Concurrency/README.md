# Arch_Timer_Concurrency

One pinned `sleep` per online CPU (up to `--max-workers`) is started together,
every PID is waited for, and each worker must show an advancing arch timer IRQ
count on its CPU and an elapsed time within tolerance. Wall time must be less
than serial execution. Repeated under per-CPU busy loops (`--bg-load 1`).

Usage: `./run.sh [--sleep-seconds N] [--tolerance-cs N] [--max-workers N] [--bg-load 0|1]`

SKIP: taskset missing, one online CPU, kernel log inaccessible.
FAIL: missing arch timer IRQ line, stalled IRQ, bad elapsed time, no overlap.
