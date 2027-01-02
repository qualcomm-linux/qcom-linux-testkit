# PREEMPT_RT scheduling under concurrent load

Concurrency level of PR81103 (support for the RT kernel). Several SCHED_FIFO
threads per CPU wake up every 1000 us while a realistic SCHED_OTHER load
runs on all CPUs at the same time. The suite runs only on a PREEMPT_RT
kernel and SKIPs elsewhere; dispatch it on an RT build.

## Usage

```sh
cd Runner/suites/Kernel/RT-tests/RT_Latency_Load_Concurrency
./run.sh [--duration 60] [--threads-per-cpu 2] [--cpus 0-7] \
         [--max-latency-goal-us 200] [--engine auto|cyclictest|python]
cat RT_Latency_Load_Concurrency.res
```

`./run.sh --help` lists every option; the YAML exposes the same ones.

## Scenario

The load starts first, in owned sessions that are stopped on exit:

- a busy loop pinned to every online CPU, isolated CPUs included;
- DRAM traffic: `stress-ng --vm` when installed, else dd passes over a
  `--mem-mb` buffer;
- storage: a `--io-mb` file written with fsync, read back and removed, in
  the evidence directory;
- a TCP stream over 127.0.0.1 with iperf3, when installed;
- hackbench scheduler messaging, when rt-tests provides it.

Then `--threads-per-cpu` SCHED_FIFO threads per CPU run for `--duration`
seconds with cyclictest (`-a -t --priospread`), or the bundled
`rt_timer_latency.py` without rt-tests. Threads on one CPU have different
priorities, so higher ones preempt lower ones while the load competes.

## Checks

- The engine completed and reported every thread.
- Every measurement task ran SCHED_FIFO (sampled from `/proc` during the run).
- No starvation: every thread completed at least 90% of its wakeups, on the
  CPU it was pinned to.
- The load kept running and its counted components (dd, storage, iperf3,
  hackbench) progressed during the measurement, and every online CPU was at
  least 80% busy (`/proc/stat`), so latency was measured under real load.
- After the load is stopped, its tools' own reports are checked
  (`rt_mixed_load_verify`). `stress-ng --vm` runs with `--verify --metrics-brief`,
  and any `fail:` line in its log (stress-ng reports memory bit errors this way)
  is a FAIL. An iperf3 or hackbench run that exited with status 1 to 128 is a
  FAIL. Not counted: iperf3 refusing a client because the loopback server is
  busy, a run that ended after the stop began (the load stops clients before
  servers and marks the stop first, so a client that sees its server go away
  is not a failure), and a run ended by a signal (status above 128, or
  iperf3 `interrupt - `). Each component's report is logged as
  `[load-report] ...`.
- The kernel log of the run has no RT throttling, atomic-context bug, RCU
  stall, soft or hard lockup, hung task, workqueue lockup, hrtimer
  interrupt overrun or OOM kill. "RT throttling activated" exists only with
  `CONFIG_RT_GROUP_SCHED`, the PASS message says when it is not set.
- With `--max-latency-goal-us`, the worst latency must not exceed it.

Per-CPU min/avg/max/p50/p99/p999 and a histogram summary are logged.
Evidence is under `results/RT_Latency_Load_Concurrency/run-*/`.

## Image applicability

Traced at meta-qcom 57fe715f and meta-qcom-distro 6e214da. Every image runs
the linux-qcom 6.18 kernel (`recipes-kernel/linux/linux-qcom_6.18.bb`, SRCREV
76cf458b). It is configured from `defconfig`, `kernel/configs/hardening.config`,
`arch/arm64/configs/prune.config` and `arch/arm64/configs/qcom.config`. Two
builds add fragments:

- debug (`ci/debug.yml`, `DEBUG_BUILD = "1"`): `kernel/configs/debug.config`
  and `arch/arm64/configs/qcom_debug.config`;
- RT (`linux-qcom-rt_6.18.bb`): `arch/arm64/configs/rt.config`.

The base image is `qcom-multimedia-image`. The overlay image is
`qcom-multimedia-proprietary-image`, which does `require
qcom-multimedia-image.bb`, so userspace is the same on both. The distro sets
`INIT_MANAGER = "systemd"` in `conf/distro/include/qcom-base.inc`.

| Image | Verdict | Packaging |
|---|---|---|
| base | SKIP | the kernel is not PREEMPT_RT, and `rt-tests` (`cyclictest`) is installed only when the kernel provider is `linux-qcom-rt` or `linux-qcom-next-rt` (`qcom-minimal-image.bb`) |
| overlay | SKIP | as base |
| debug | SKIP | as base |
| RT | runs | `rt.config` sets `CONFIG_PREEMPT_RT=y`, and `qcom-minimal-image.bb` installs `rt-tests`; `CONFIG_RT_GROUP_SCHED` is not set, so RT throttling is not reported |

The SKIP is by design. With `--required 1` it becomes a FAIL.
