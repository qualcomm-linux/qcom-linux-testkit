# PREEMPT_RT scheduling latency KPI

KPI level of PR81103 (support for the RT kernel). `RT_Kernel_Validation`
confirms the kernel is PREEMPT_RT; this suite measures how quickly it
schedules a SCHED_FIFO thread when its timer expires, on every CPU, idle and
under load. It runs only on a PREEMPT_RT kernel and SKIPs elsewhere, so
dispatch it on an RT build (`performance_linux-qcom-rt-6.18`,
`qcom-distro_linux-qcom-rt-6.18` or `qcom-distro_linux-qcom-next-rt`).

## Usage

```sh
cd Runner/suites/Kernel/RT-tests/RT_Latency_KPI
./run.sh [--duration 20] [--samples 3] [--warmup 5] [--cpus 0-7] \
         [--max-latency-goal-us 100] [--load 0|1] [--engine auto|cyclictest|python]
cat RT_Latency_KPI.res
```

`./run.sh --help` lists every option. In LAVA set the matching YAML
parameters (`DURATION`, `SAMPLES`, `LATENCY_CPUS`, `MAX_LATENCY_GOAL_US`,
...).

## Measurement

- One SCHED_FIFO thread per selected CPU (all online CPUs allowed to the
  shell by default), priorities spread down from 95, absolute 1000 us
  wakeups, memory locked and `/dev/cpu_dma_latency` held at 0.
- Engine: `cyclictest` from rt-tests (meta-qcom installs it with the RT
  kernel) with `-c monotonic -a -t --priospread -h --json`, so a wall-clock
  step (NTP, RTC) cannot end a sample early. Without rt-tests the bundled
  `Runner/utils/rt_timer_latency.py` runs the same loop, one forked SCHED_FIFO
  process per thread, with `clock_nanosleep(TIMER_ABSTIME)`; its values
  include interpreter overhead. `--engine python` forces it.
- Scenarios: idle, then under the mixed load of `rt_mixed_load_start`
  (a busy loop pinned to every online CPU, stress-ng or dd DRAM traffic,
  storage writes with fsync, an iperf3 stream over 127.0.0.1 and hackbench
  when installed). Each scenario has a discarded warm-up and `--samples`
  samples of `--duration` seconds.
- A sample counts only when every thread reported, ran SCHED_FIFO on its
  pinned CPU and completed at least 90% of its wakeups, and, under load, the
  load kept running with every CPU at least 80% busy. Otherwise it FAILs.
- After the load scenario, once the load is stopped, its tools' own reports are checked
  (`rt_mixed_load_verify`). `stress-ng --vm` runs with `--verify --metrics-brief`,
  and any `fail:` line in its log (stress-ng reports memory bit errors this way)
  is a FAIL. An iperf3 or hackbench run that exited with status 1 to 128 is a
  FAIL. Not counted: iperf3 refusing a client because the loopback server is
  busy, a run that ended after the stop began (the load stops clients before
  servers and marks the stop first, so a client that sees its server go away
  is not a failure), and a run ended by a signal (status above 128, or
  iperf3 `interrupt - `). Each component's report is logged as
  `[load-report] ...`.

## Results

The log and `results/RT_Latency_KPI/run-*/kpi.txt` show, per scenario, the
median/min/max over samples of the worst, average and p99 latency (us), the
per-CPU median and worst maximum, and a histogram summary in ranges. Each
sample keeps the engine's JSON, histogram and per-thread table. Build and
measurement provenance (kernel, engine, command line, isolated and
nohz_full CPUs, clocksource, RT bandwidth) is in `provenance.txt`.

Without `--max-latency-goal-us` the suite passes once the KPI is collected
from valid samples and the kernel logged no RT throttling, atomic-context
bug, RCU stall, lockup, hung task or OOM kill during the run. With a goal
the worst latency of all samples must not exceed it.
