# Arch_Timer_Validation

Functional validation of the ARM architected timer (CPUSS arch timer).

Checks:
- `arch_sys_counter` is registered and is the current clocksource;
- every online CPU uses `arch_sys_timer` as its clockevent;
- the DT has an enabled `arm,armv8-timer` (or `arm,armv7-timer`) node;
- the counter rate the kernel logs (`arch_timer: cp15 timer running at ...`)
  is within 1 MHz..1 GHz, equals the DT `clock-frequency` when the node has
  one, and matches `--expected-mhz` within 1% when given;
- the `arch_timer` PPI is in `/proc/interrupts`, and for each online CPU a
  pinned `sleep` advances that CPU's interrupt count and measures within
  tolerance;
- CLOCK_MONOTONIC_RAW is monotonic over 200000 ns samples (python3);
- no timer errors in dmesg.

The logged rate is what the kernel registered (DT `clock-frequency`, else
CNTFRQ_EL0), and the sleep time is measured on the same counter, so neither
proves how fast the counter really runs. `Arch_Timer_Rate_Accuracy` measures
that against an independent clock.

Usage: `./run.sh [--sleep-seconds N] [--tolerance-cs N] [--expected-mhz N]`

The `SLEEP_SECONDS`, `SLEEP_TOLERANCE_CS`, `EXPECTED_MHZ` and `ARCH_TIMER_*`
environment variables are no longer read; use the options above.

SKIP: non-ARM target, no device tree (ACPI), rate line missing from the kernel log
and no DT rate, taskset, python3 or dmesg unavailable. Missing or wrong
clocksource, clockevent, DT node on a DT boot, or IRQ is FAIL.
Evidence is under `results/Arch_Timer_Validation/run-*/` in the directory the
suite is started from.
