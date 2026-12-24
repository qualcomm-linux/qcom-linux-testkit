# Arch_Timer_Stability

Runs `--iterations` pinned sleeps rotating over online CPUs. Every iteration
asserts the CPU's arch timer IRQ count advanced, elapsed time is in tolerance
and the clocksource is still `arch_sys_counter`. The first failing iteration
is reported and the loop stops.

After the run, system-wide resources are compared with the start
(`system_resource_snapshot`): open file handles may grow by at most 256,
tasks by 64, and the memory the kernel holds for itself (`kernel_kb`) by
`--mem-growth-kb` (default 20480). MemAvailable is logged but not judged,
because page cache moves it. The kernel log is checked for timer errors.

Usage: `./run.sh [--iterations N] [--sleep-seconds N] [--tolerance-cs N] [--mem-growth-kb N]`

The `ITERATIONS`, `SLEEP_SECONDS`, `SLEEP_TOLERANCE_CS`, `MEM_GROWTH_KB` and
`ARCH_TIMER_PROC_INTR` environment variables are no longer read; use the
options above.

SKIP: taskset missing, kernel log inaccessible.
Evidence is under `results/Arch_Timer_Stability/run-*/`.
