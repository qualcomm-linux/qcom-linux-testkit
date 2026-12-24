# Arch_Timer_Rate_Accuracy

Checks that the ARM architected counter really runs at the rate the kernel
registered for it. `drivers/clocksource/arm_arch_timer.c` takes that rate
from the DT `clock-frequency` when the timer node has one, else from
CNTFRQ_EL0, and registers the `arch_sys_counter` clocksource with it, so
CLOCK_MONOTONIC_RAW advances by counter ticks divided by that rate. If
firmware programs CNTFRQ_EL0 (or the DT states a frequency) that differs
from the real counter clock, every kernel time runs fast or slow, and
nothing that reads the same counter can notice.

The suite times CLOCK_MONOTONIC_RAW against the second edges of an RTC
(the PMIC RTC on Qualcomm boards). The RTC counts seconds through a clock
path independent of CNTFRQ_EL0 and the DT `clock-frequency`, though it is
often derived from the same crystal (XO), so the suite detects a counter
rate that is mis-programmed or misreported, not the crystal's own error:

- three edges, at the start, middle and end of `--window` seconds, are each
  bracketed between the last RTC read that returned the old second and the
  first that returned the new one; the bracket width is the measurement
  uncertainty;
- the rate error in ppm, less that uncertainty, must be within `--max-ppm`;
- the two halves of the window must agree within `--max-half-diff-ppm`
  (default 50) plus both uncertainties, which catches a counter that stalls,
  jumps or changes speed: a 10 ms stall in a 15 s half is about 667 ppm,
  while healthy boards differ by a few ppm.

KPI lines report the error, its uncertainty, the measured counter frequency
and the RTC read time. The RTC is read with RTC_RD_TIME through
`Runner/utils/arch_timer_client.py` (which reuses `rtc_validation_runner.py`),
or through `/sys/class/rtc/rtcN/since_epoch` when the device node is not
readable, also for an explicit `--rtc` that is absent or unreadable. Without
any RTC, a kernel synchronized by NTP provides the reference instead: its
frequency correction is the counter error. `kernel/time/ntp.c` clamps that
correction to +/-500 ppm (MAXFREQ), so this path can only judge errors below
the clamp, and a correction at the clamp is a FAIL because the counter may be
off by more.

Usage:

```
./run.sh [--window S] [--max-ppm X] [--max-half-diff-ppm X] [--rtc DEV]
```

Defaults: 30 s window, 500 ppm, 50 ppm between halves. Crystal tolerances
are tens of ppm, while a wrong CNTFRQ_EL0 is usually off by percent (10000
ppm and more).

SKIP: not ARM, python3 missing, no readable RTC and NTP unsynchronized, an
explicit `--rtc` that is absent or unreadable with no readable sysfs time, or
an RTC so slow to read that the uncertainty exceeds `--max-ppm` (use a longer
window). FAIL: `--rtc` is not a `/dev/rtc*` path, clocksource is not
`arch_sys_counter`, the selected RTC cannot be read, the NTP correction is
saturated, the rate error or its change within the window is beyond the
limit. With NTP synchronized the kernel may write the RTC every 11 minutes;
the suite warns about it, because such a write moves an RTC edge.

Evidence: `results/Arch_Timer_Rate_Accuracy/run-*/` (RTC inventory, client
output).
