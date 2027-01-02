# CPUFreq_Governor_Load_Residency_Validation

Functional suite for CPU DCVS: the dynamic governor (schedutil by default)
must follow the load. For every CPUFreq policy with an online CPU it reads
how long the policy spent at each frequency over four windows, run on all
policies at once, and judges the share of each window spent in the top
band, the OPPs at or above `--band-pct` of the effective maximum
(`cpuinfo_max_freq`, or `scaling_max_freq` when a frequency QoS such as a
cpufreq cooling device holds it lower; the active cooling device is named).

| Window | Load | Pass when |
|---|---|---|
| `idle` | none | top-band share below `--high-max-pct` |
| `light` | one CPU per policy (its first affected CPU, `taskset`) spins until `/proc/uptime` advances two ticks (10 to 20 ms), then sleeps 180 ms, and stops by itself at the window end plus 30 s | top-band share below `--high-max-pct` |
| `full` | a busy loop pinned to every online CPU (unpinned, one per online CPU, without `taskset`) | top-band share at least `--full-min-pct` |
| `control` | the `performance` governor | top-band share at least `--high-max-pct`; otherwise the residency evidence is blind and the other verdicts cannot be trusted |

A governor that keeps the CPUs at the top OPP whatever the load fails
`idle` and `light`; one that never ramps fails `full`. The control window
is the negative control: the same measurement must flag a policy held at
the top.

```sh
cd Runner/suites/Kernel/DCVS/CPUFreq_Governor_Load_Residency_Validation
./run.sh [--governor G] [--policies "policy0 policy4"] [--idle-seconds S]
         [--light-seconds S] [--full-seconds S] [--control-seconds S]
         [--settle-seconds S] [--band-pct N] [--high-max-pct N] [--full-min-pct N]
cat CPUFreq_Governor_Load_Residency_Validation.res
```

## Sequence

Every command the run issues (governor and `scaling_setspeed` writes, with
the value read back, `stats/time_in_state` snapshots, load loops) is
printed as a `Command:` line before it runs.

0. Seed the clock (`ensure_reasonable_clock`, then `wait_for_time_sync` for
   up to 20 s) before the first console line; a clock that does not
   synchronize is a warning naming the date in use. Windows are timed by the
   kernel counters and `get_monotonic_seconds`, not by the wall clock.
1. Select the policies (`cpufreq_select_policies`: no policy while the
   devicetree declares DVFS is FAIL). A policy without an online CPU is
   not judged; when none of the selected policies has one, the result is
   SKIP naming them. A policy that lacks `--governor` and runs a static governor
   (performance, powersave, userspace) is SKIP; one that lacks it but runs
   another dynamic governor is judged under that one, with a warning.
2. Save every governor (and a userspace request), select `--governor`,
   wait `--settle-seconds`.
3. Residency: the delta of `stats/time_in_state` (`CONFIG_CPU_FREQ_STAT`)
   between the start and the end of a window; without it,
   `scaling_cur_freq` sampled every 0.5 s. Each policy prints its
   `kHz ticks` table per window, the visited OPPs and the mean MHz. A
   window with no residency recorded is FAIL; a top band that starts at or
   below `cpuinfo_min_freq` (every OPP in it) is SKIP for that window.
   At each window start and end the run-queue state schedutil reads (root
   cfs_rq of `sched/debug`, when debugfs is mounted) is printed per CPU. An
   idle or light FAIL names the CPUs whose root `h_nr_runnable` exceeds
   `h_nr_queued` with nothing running: a kernel runnable accounting leak
   that makes idle CPUs look busy to schedutil.
   Each window also prints the busy share of every CPU of the policy over
   the window (`/proc/stat`, `[<policy>-<window>-busy]` lines), and every
   verdict line carries it, so an idle or light FAIL names the load it was
   judged against (a first-boot service or a leftover process shows there).
4. `light` and `full` check that their load ran: each task still alive and
   at least 2% (light) or 50% (full) of a CPU over the window, else FAIL.
   Each task's measured CPU share is printed. When neither load window
   ran (no `taskset` or sub-second sleep for `light`, both disabled), the
   result is SKIP naming why, or FAIL when a FAIL was recorded: idle and
   control alone do not show that the governor follows the load.
5. Restore the governors (FAIL when one does not read back) and scan the
   kernel log of the run for cpufreq faults (`cpufreq_kernel_log_errors`).
   The `cpufreq-klog` report prints every line the scan looked at as
   COUNTED, BENIGN or NOT COUNTED (a fault block of another owner) with the
   rule that decided it; an unreadable kernel log names the failing source.
   A table `RESIDENCY` (window, policy, governor, band, effective max,
   visited, mean MHz, top %, limit, verdict) is printed at the end.

## Thresholds

`--band-pct` 90 and `--high-max-pct` 50: a governor holding the top OPP
spends close to all of a window there, a healthy one reaches it only in
bursts. A light load can keep a big core at its upper-middle OPPs, which is
why the band starts at 90% of the maximum. `--full-min-pct` 50: with every
CPU busy schedutil requests the maximum within one rate-limit period; the
margin covers a cooling cap that moves during the window (the lower of the
start and end maximum is used).

## Parameters

| YAML | Option | Default |
|---|---|---|
| `RESIDENCY_GOVERNOR` | `--governor` | schedutil |
| `CPUFREQ_POLICIES` | `--policies` | every policy |
| `RESIDENCY_IDLE_SECONDS` | `--idle-seconds` | 120 |
| `RESIDENCY_LIGHT_SECONDS` | `--light-seconds` | 120 (0 skips) |
| `RESIDENCY_FULL_SECONDS` | `--full-seconds` | 30 (0 skips) |
| `RESIDENCY_CONTROL_SECONDS` | `--control-seconds` | 10 (0 skips) |
| `RESIDENCY_SETTLE_SECONDS` | `--settle-seconds` | 10 |
| `RESIDENCY_BAND_PCT` | `--band-pct` | 90 |
| `RESIDENCY_HIGH_MAX_PCT` | `--high-max-pct` | 50 |
| `RESIDENCY_FULL_MIN_PCT` | `--full-min-pct` | 50 |

## Related suites

Every OPP pinned with a timed loop (runtime against frequency ratio) is
`Kernel/DCVS/CPUFreq_Effective_Frequency_Validation`; the ramp time to the
cap under a pinned load is `Kernel/KPI/CPUFreq_Load_Ramp_KPI`; the accuracy
of `time_in_state` itself is `Kernel/Baseport/CPUFreq_Stats_Accounting`;
governor switching under load is `Kernel/Baseport/CPUFreq_Governor_Stability`
and `CPUFreq_Concurrent_Clients`.

## Image applicability

Traced at meta-qcom 86333f14 and meta-qcom-distro 330e65e. The linux-qcom
kernels build the arm64 `defconfig`: `CONFIG_CPU_FREQ_GOV_SCHEDUTIL=y`
(default governor), `CONFIG_CPU_FREQ_GOV_PERFORMANCE=y`,
`CONFIG_CPU_FREQ_STAT=y`, `CONFIG_ARM_QCOM_CPUFREQ_HW=y`. `taskset` is in
`util-linux` (`packagegroup-qcom-test-pkgs`, pulled by
`qcom-multimedia-image.bb`).

| Image | Verdict |
|---|---|
| base, overlay (`require qcom-multimedia-image.bb`), debug, RT | runs |
| debian, ubuntu, centos | runs: `taskset` in `util-linux`, same cpufreq sysfs ABI |

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
