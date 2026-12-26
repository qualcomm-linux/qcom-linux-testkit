# PREEMPT_RT scheduling stability under load

Stability level of PR81103 (support for the RT kernel). The loaded latency
test of `RT_Latency_Load_Concurrency` runs as a soak: the mixed load stays
up for the whole run while the measurement repeats in back-to-back
intervals. The suite runs only on a PREEMPT_RT kernel and SKIPs elsewhere;
dispatch it on an RT build.

## Usage

```sh
cd Runner/suites/Kernel/RT-tests/RT_Latency_Load_Stability
./run.sh [--duration 180] [--interval-length 30] [--threads-per-cpu 1] \
         [--max-latency-goal-us 200] [--engine auto|cyclictest|python]
cat RT_Latency_Load_Stability.res
```

The CI default (`DURATION: "180"`) is three minutes; use a longer
`--duration` for a real soak.

## Checks per interval

- The engine completed, every thread reported and ran SCHED_FIFO on its
  pinned CPU with at least 90% of its wakeups.
- Every load component is alive and its counters advanced.
- No RT scheduler fault in the kernel log of the interval (the classes of
  `RT_Latency_Load_Concurrency`).
- Resource health against the baseline taken once the load is up, judged by
  `system_resource_growth`: threads outside the load sessions (the load
  itself keeps spawning and reaping hackbench and dd workers) may grow by at
  most 64, allocated file handles by 1024, slab by 32 MiB and kernel-held
  memory (`kernel_kb`) by 64 MiB; `MemAvailable` may fall by at most 20%.
- With `--max-latency-goal-us`, the interval maximum must not exceed it.

After the load is stopped, its tools' own reports are checked
(`rt_mixed_load_verify`). `stress-ng --vm` runs with `--verify --metrics-brief`,
and any `fail:` line in its log (stress-ng reports memory bit errors this way)
is a FAIL. An iperf3 or hackbench run that exited with status 1 to 128 is a
FAIL. Not counted: iperf3 refusing a client because the loopback server is
busy, a run that ended after the stop began (the load stops clients before
servers and marks the stop first, so a client that sees its server go away
is not a failure), and a run ended by a signal (status above 128, or
iperf3 `interrupt - `). Each component's report is logged as
`[load-report] ...`.

Each interval's min/avg/p99/max latency, fewest wakeups and resource
sample are logged and kept in `intervals.tsv`, followed by the
median/min/max of the interval maxima. The suite FAILs with the count of
bad intervals and the first one with its reasons. Faults logged between
intervals are caught by a final scan of the whole run.
