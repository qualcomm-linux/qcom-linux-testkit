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
  most 64, allocated file handles by 1024 and slab by 32 MiB; `MemAvailable`
  may fall by at most 20%. Kernel-held memory (`kernel_kb`) is logged for
  each interval but not judged there: under the load it swings by tens of MB
  both ways (per-CPU page lists, loopback TCP socket pages, pages in flight).
- With `--max-latency-goal-us`, the interval maximum must not exceed it.

After the load is stopped and 2 s have passed, `kernel_kb` may be at most
64 MiB above the value taken before the load started; this finds memory the
kernel keeps after the load, not the churn while it runs. When the load cannot be
stopped, the suite FAILs for that and does not judge `kernel_kb`.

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
