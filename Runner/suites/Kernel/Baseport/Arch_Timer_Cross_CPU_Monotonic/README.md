# Arch_Timer_Cross_CPU_Monotonic

Checks that the ARM architected counter reads as one clock on every CPU.
The system counter is shared, and Linux reads it on each CPU (CNTVCT_EL0
through the vDSO, with the ordering barriers of the arm64 counter access).
A per-CPU virtual offset left by firmware, a CPU whose counter is not
synchronized, or an unstable-counter erratum makes one CPU read a time
earlier than another CPU already returned, which breaks every timestamp
ordering in the system. A single-CPU monotonic loop cannot see this.

For every pair of selected CPUs, `Runner/utils/arch_timer_client.py
cross-cpu` pins one process to each CPU. They pass clock readings back and
forth through shared memory: each side reads the clock only after it has
seen the other side's reading, so its own reading must not be smaller. Each
pair runs `--rounds` hand-offs with CLOCK_MONOTONIC_RAW and again with
CLOCK_MONOTONIC. Any backward reading is a FAIL naming the CPUs, the clock,
the count and the worst step. A KPI line reports the shortest hand-off and
the largest offset between two CPUs this run could still have missed.

Usage:

```
./run.sh [--cpus LIST] [--rounds N] [--timeout S]
```

Defaults: every online CPU, 20000 rounds, 600 s bound.

SKIP: not ARM, python3 missing, fewer than two CPUs. FAIL: clocksource is
not `arch_sys_counter`, `--cpus` names an offline CPU, a backward reading,
a pair that could not be pinned or stalled, or the bound was reached.
Evidence: `results/Arch_Timer_Cross_CPU_Monotonic/run-*/`.
