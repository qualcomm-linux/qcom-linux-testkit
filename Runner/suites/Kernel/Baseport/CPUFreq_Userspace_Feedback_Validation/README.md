# CPUFreq_Userspace_Feedback_Validation

Requests every frequency of each CPUFreq policy's table through the userspace
governor (`scaling_setspeed`) with the policy limits open, and checks that the
reported frequency follows the request while a pinned CPU of the policy is
busy. A thermal, QoS or Limits Management hardware (LMh) cap is detected and
named instead of failing. A pinned-runtime ratio is reported as a KPI, and an
optional phase checks that schedutil raises the frequency under load.

Uses runtime discovery on Yocto, Debian, Ubuntu and CentOS, including fixed-tool ramdisks. Yocto uses the image-provided tools. On Debian, Ubuntu and CentOS a missing required command is installed through the shared package provider (`Runner/config/pkg_command_map.conf`); a command that is still missing produces SKIP.

| Option | Default |
|---|---|
| `--timeout` | `60`, bounds each settling and sampling window |
| `--exercise` | `0` |
| `--samples` | `5` |
| `--tolerance-percent` | `5` |
| `--load-seconds` | `0`, no load phase |
| `--budget` | `900`, seconds for all frequency requests (60..7200, above `2 * --timeout + 5`) |

Run from this suite directory:

```sh
./run.sh --exercise 1
./run.sh --exercise 1 --samples 10 --tolerance-percent 3
./run.sh --exercise 1 --load-seconds 15
```

## Gap against the existing CPUFreq suites

`CPUFreq_Governor_Stability` cycles the non-userspace governors and pins
min=max to one table frequency, so it reads the request through the limits.
`CPUFreq_Validation` and `CPUFreq_ABI_Integrity` check the sysfs ABI. None
drives the userspace governor across the whole table with the limits open or
reads the hardware's own report back. This suite does not pin min=max.

## Procedure and verdict

Requires cpufreq sysfs with frequency tables (cpufreq_policy_spread_freqs, boost entries only while
boost is on), writable userspace
controls and `taskset`. Each policy is saved with cpufreq_policy_snapshot
(governor, userspace speed, `scaling_min_freq` and `scaling_max_freq`), and
cleanup restores every changed policy with cpufreq_restore_policy_logged.
`scaling_max_freq` reads the aggregate of every freq QoS limit, a cooling
device's cap among them, so the restore writes a limit back only while it
reads what this run left there (cpufreq_restore_limit): a limit held at a
cooling cap is reported, and one another writer changed is left in place
with a warning. A restore that fails, for example with every CPU of the
policy offline, is retried once at the end. Policies that were not changed
are left alone. When a cooling device of the policy is active at the
snapshot, its limits are not widened or written back, and only the table
frequencies inside its current limits are requested; the others SKIP.
While one policy is measured,
the other controllable policies are lowered to their lowest frequency, to
avoid shared-rail interference without a board table.

For each table frequency, after the `scaling_setspeed` write:

1. **Cap detection** (cpufreq_policy_request_held). An active thermal
   cooling device of type `cpufreq-cpuN` for a CPU of the policy
   (`cur_state` above 0), or an effective `scaling_max_freq` below the
   request (freq QoS, for example a thermal clamp), holds the request. That
   frequency SKIPs and names the holder, for example
   `held by cooling=cooling_device3:2/9`.
2. **Request level.** With the policy CPU busy, `scaling_cur_freq` must report
   two consecutive values within `--tolerance-percent` of the request, then
   every one of `--samples` samples must be within it, all inside one
   `--timeout` window. A mismatch FAILs unless a cap appeared during sampling,
   which SKIPs and names it.
3. **Hardware feedback.** cpufreq_policy_cur_source names what
   `cpuinfo_cur_freq` measures. On qcom-cpufreq-hw without the LMh throttle
   interrupt (`dcvsh-irq-<cpu>`) it is the perf_state readback of the
   request, which must follow the request within the tolerance, else FAIL.
   With that interrupt, or with another driver, it is the hardware or
   firmware vote, which limits can hold below the request, so it is logged
   (with the LMh interrupt count) as evidence only. An unusable
   `cpuinfo_cur_freq` is logged.

The pinned-runtime ratio is a KPI. One fixed pinned shell loop runs at the
highest and lowest frequency, and the deviation of its runtime ratio from the
frequency ratio is logged as `[KPI] ... (reported, not judged)`. No threshold
is asserted until per-board data exists. Shell loop runtime does not scale
linearly with frequency, because memory and cache latency do not.

With `--load-seconds`, schedutil is selected and `stress-ng --cpu 1` runs
pinned to the policy CPU. `scaling_cur_freq` must rise above the lowest
frequency and stay inside the table range. A cap SKIPs that phase. The
workload is stopped before the next policy.

Duration: a request that settles takes a few seconds, but one whose feedback
never settles costs up to `--timeout`, and twice that when `cpuinfo_cur_freq`
is also compared. With up to 64 table frequencies per policy, a stalled policy
could otherwise run for more than an hour, so all frequency requests share
`--budget` on the monotonic clock (`time_budget_fits`). A request starts only
when the longest one (`2 * --timeout + 5` seconds) still ends inside the
budget, so `--budget` must exceed that. The requests left out are named in one
FAIL, and the FAILs already recorded are kept. The worst case is `--budget`,
plus the pinned-runtime KPI and the optional load phase (`--load-seconds` plus
a few seconds) of each policy, and cleanup.

Settling observations are in `<policy>-<kHz>-settling.log`, samples in
`<policy>-<kHz>.log`, hardware samples in `<policy>-<kHz>-hw.log`, command
diagnostics in `*.stderr.log`.

PASS requires at least one frequency validated. Logs are under
`./results/CPUFreq_Userspace_Feedback_Validation/run-*`, each invocation starts
fresh. The result file is `./CPUFreq_Userspace_Feedback_Validation.res`.

State-changing tests require isolated hardware with no competing CPUFreq or
thermal policy manager.

Yocto parameters:

The Yocto definition explicitly selects `EXERCISE=1`. Direct invocation retains the passive `--exercise 0` default.

| Parameter | Default | CLI option |
| --- | --- | --- |
| `TIMEOUT` | `60` | `--timeout` |
| `EXERCISE` | `1` | `--exercise` |
| `SAMPLES` | `5` | `--samples` |
| `TOLERANCE_PERCENT` | `5` | `--tolerance-percent` |
| `LOAD_SECONDS` | `null` | `--load-seconds` |
| `BUDGET` | `null`, runner default `900` | `--budget` |

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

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
| base | runs | `CONFIG_CPU_FREQ_GOV_USERSPACE=y`, `CONFIG_ARM_QCOM_CPUFREQ_HW=y`, `CONFIG_CPU_FREQ_STAT=y` (`defconfig`); `stress-ng` from `packagegroup-qcom-utilities-profile-utils` (`qcom-console-image.bb`) |
| overlay | runs | as base |
| debug | runs | as base |
| RT | runs | as base; `rt.config` sets `CONFIG_PREEMPT_RT=y` and leaves cpufreq unchanged |
