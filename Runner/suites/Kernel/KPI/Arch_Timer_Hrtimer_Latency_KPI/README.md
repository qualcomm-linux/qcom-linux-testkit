# Arch_Timer_Hrtimer_Latency_KPI

Measures how late high resolution timers wake their task, per CPU. Every
hrtimer of a CPU is programmed into that CPU's tick device, the
`arch_sys_timer` clockevent (`arch_timer_set_next_event_virt/phys`, or the
erratum variant), so this is the latency of the arch timer interrupt path
as user space sees it. The suite first checks that each selected CPU's
clockevent is `arch_sys_timer` and that its `/proc/timer_list` tick device
has the `hrtimer_interrupt` event handler, which the kernel installs when it
switches the CPU to high resolution mode. In low resolution mode timers
expire from the periodic tick, so the latency would be the tick period.

Two timer interfaces are measured on each CPU in turn, with the measuring
thread pinned to it, SCHED_FIFO `--priority` and a 1 ns timer slack:

- **nanosleep**: `clock_nanosleep(CLOCK_MONOTONIC, TIMER_ABSTIME)` to the
  next period, latency = wake time - expiry. cyclictest (rt-tests) is used
  when installed, with `--laptop` so it does not hold the CPUs out of idle
  through `/dev/cpu_dma_latency`; otherwise `Runner/utils/arch_timer_client.py
  latency`, which uses the same method. Both run with idle states enabled,
  as on a product.
- **timerfd**: a periodic absolute timerfd, latency of each read after the
  oldest expiry it reports, so a read N periods late counts as N periods of
  latency (client only).

KPI lines give min, avg, p50, p90, p99, p99.9 and max latency, missed
periods and the worst p99 over CPUs. Missed periods are reported, not
judged: the late wakeup behind them is already in the latency limits. For
cyclictest the samples and percentiles include the histogram overflows
(the histogram spans twice `--max-p99-us`, at most 10000 us), and a p99
that falls among the overflows is a FAIL whatever the limit. A wakeup before the expiry is always a
FAIL (the timer fired early). A p99 above `--max-p99-us` (default 2000) or
a worst case above `--max-us` (default 20000) is a FAIL; the defaults are
deliberately generous for non-RT kernels.

Usage:

```
./run.sh [--cpus LIST] [--interval-us N] [--loops N] [--priority N]
         [--max-p99-us N] [--max-us N] [--tool auto|python|cyclictest]
```

SKIP: not ARM, neither python3 nor cyclictest available, `--tool
cyclictest` without cyclictest. Without python3 but with cyclictest only the
nanosleep half runs: its results are reported, and the suite finishes SKIP
(FAIL if a nanosleep check failed) because the timerfd coverage is missing.
FAIL: a selected CPU without the `arch_sys_timer` clockevent or not in high
resolution mode (event handler other than `hrtimer_interrupt`, or
`/proc/timer_list` unreadable), `--cpus` with an offline CPU, a measurement
that did not run, an early wakeup or a limit exceeded. Evidence: `results/Arch_Timer_Hrtimer_Latency_KPI/run-*/`.
