# Arch_Timer_Stability

Runs `--iterations` pinned sleeps rotating over online CPUs. Every iteration
asserts the CPU's arch timer IRQ count advanced, elapsed time is in tolerance
and the clocksource is still the arch counter. After the run: fd count,
process count, MemAvailable (limit `--mem-growth-kb`) and dmesg are checked.
The first failing iteration is reported and the loop stops.

Usage: `./run.sh [--iterations N] [--sleep-seconds N] [--tolerance-cs N] [--mem-growth-kb N]`

SKIP: taskset missing, kernel log inaccessible.
