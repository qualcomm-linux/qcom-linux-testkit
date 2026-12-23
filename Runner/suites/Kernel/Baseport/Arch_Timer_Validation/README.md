# Arch_Timer_Validation

Functional validation of the ARM architected timer (CPUSS arch timer, PR46085).

Checks: arch counter clocksource registered and current; one arch timer
clockevent per online CPU; DT `timer` node compatible; counter rate from the
kernel log in 1..1000 MHz; arch timer PPI present in `/proc/interrupts`; for
each online CPU a pinned `sleep` advances that CPU's interrupt count and
measures within tolerance; CLOCK_MONOTONIC_RAW monotonic over 200000 ns samples (python3; SKIP without it); no timer errors in dmesg.

Usage: `./run.sh [--sleep-seconds N] [--tolerance-cs N]`

SKIP: non-ARM target, no DT node, rate line missing from dmesg, taskset or
dmesg unavailable. Missing or wrong clocksource, clockevent or IRQ is FAIL.
Evidence is under `results/`. Not covered: concurrency, stability and KPI
levels (see PR description).

Counter rate: the dmesg rate is cross-checked against the DT `clock-frequency` property (1%) and, when given, `--expected-mhz` / `EXPECTED_MHZ`. SKIP only when neither dmesg nor DT provides a rate.
