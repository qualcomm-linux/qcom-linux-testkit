# CPUFreq_Hotplug_Policy_Race_Stress

Stress suite for the CPUFreq core under CPU hotplug. It races hotplug of
every policy's CPUs (CPU0 always stays online) against governor switches,
`scaling_max_freq` writes, schedutil `rate_limit_us` writes,
`cpufreq_stats` resets and readers on the same policy, all started at one
barrier and stopped at one deadline, through `cpufreq_concurrency_run` in
its hotplug mode.

Taking the last CPU of a policy offline stops and exits its governor and
leaves the policy inactive, answering every attribute with EBUSY; the
first CPU back restarts `last_governor` (`__cpufreq_offline()`,
`cpufreq_online()`). With schedutil, the tunables directory is freed and
recreated, so `rate_limit_us` disappears while the policy is inactive.

```sh
cd Runner/suites/Kernel/DCVS/CPUFreq_Hotplug_Policy_Race_Stress
./run.sh [--duration S] [--loaders N] [--dwell-ms N] [--write-timeout S]
         [--roles "hp gov gov lim rl st rd rd"] [--time-budget S]
cat CPUFreq_Hotplug_Policy_Race_Stress.res
```

The runner needs root, works standalone and under LAVA, and writes
evidence to `./results/CPUFreq_Hotplug_Policy_Race_Stress/`. Every CPU it
takes offline is registered and brought back online on exit or a signal.

## Clients

| Role | Action |
|---|---|
| `hp` | takes the policy's hot-pluggable CPUs offline, then online, every `--dwell-ms`; a write taking longer than `--write-timeout` fails |
| `gov` | switches between the available governors |
| `lim` | writes `scaling_max_freq` across the table; not started for a policy with an active cpufreq cooling device at the start, whose `scaling_max_freq` reads the cap |
| `rl` | writes schedutil `rate_limit_us` 0, 500, 2000, 10000; when `--roles` has no `gov`, a policy not on schedutil is switched to it before the race (its governor is restored after) |
| `st` | writes `stats/reset` and reads the stats files |
| `rd` | reads the policy attributes |

`--loaders` busy loops keep the CPUs loaded for the whole run. Every policy
is saved with `cpufreq_policy_save` and restored with
`cpufreq_saved_policies_restore`, which writes a limit back only while it
reads a value the race left. A policy with an active cpufreq cooling
device at the save gets back only its governor. For the others the user
maximum is set to `cpuinfo_max_freq` before the clients start, and
`cpufreq_policy_saved_max_check` replaces a saved maximum that was a
firmware cap, so that cap is not restored as the user limit.

## Checks

- every client ran, and all of them ran together for at least half of
  `--duration` (`cpufreq_concurrency_overlap`); a policy whose CPUs all go
  offline must have been inactive at least once;
- every request returned success, the EBUSY of an inactive policy, or for
  `rate_limit_us` the ENOENT or ENODEV of a schedutil tunables directory
  that a governor switch or an inactive policy removed, or the EACCES
  (as root) of the write's `O_CREAT` open while that directory exists
  without its attribute (counted as `removed`, `sugov_exit()` drops it),
  and every `rl` client had at least
  one write accepted; no hotplug write hung;
- afterwards every CPU is online, every policy has the governor and limits
  it had before and a valid governor, a policy back on schedutil has its
  `rate_limit_us` again and reads the saved value back once written, and
  `stats/total_trans` equals the sum of `stats/trans_table`. Both are
  read again up to five times when the governor changed the frequency
  between the two reads; if it did so on every reading, the sum must lie
  between `total_trans` read before and after the table. A policy inactive at the start (EBUSY) is
  not compared; a lower `scaling_max_freq` held by an active cpufreq
  cooling device (the busy race can heat the SoC) or a driver cap is
  logged with the caps, not failed, and so is a higher one when a cap held
  at the start has lifted;
- the kernel log of the race has no CPU bring-up or teardown failure, no
  soft or hard lockup, RCU stall or workqueue lockup, no other fault block
  or hung task whose header, stack or work function names a CPU hotplug
  callback, cpufreq or schedutil (`cpu_hotplug_fault_report`), and no
  cpufreq driver error
  (`cpufreq_kernel_log_errors`). Idle-path frames do not attribute a
  fault: a driver warning raised from an interrupt on an idle CPU is
  logged as another fault, not counted;
- with kmemleak enabled, no cpufreq, schedutil or hotplug object leaks.

A policy that holds CPU0 (for example the only policy on rb1/qcm2290) is
raced with its other CPUs only, so it never becomes inactive; the run says
so. No policy with a hot-pluggable CPU is SKIP.

LMh throttling during an offline (qualcomm-linux/kernel#1792) needs the SoC
hot enough to throttle, which the race does not reach: the `dcvsh-irq-N`
counts are logged as evidence only.

## Parameters

| YAML | Option | Default |
|---|---|---|
| `RACE_DURATION` | `--duration` | 60 |
| `RACE_LOADERS` | `--loaders` | online CPUs, at most 4 |
| `RACE_DWELL_MS` | `--dwell-ms` | 100 |
| `RACE_WRITE_TIMEOUT` | `--write-timeout` | 20 |
| `RACE_ROLES` | `--roles` | `hp gov gov lim rl st rd rd` |
| `RACE_TIME_BUDGET` | `--time-budget` | 900 |

A `--duration` that does not fit `--time-budget` with about 90 s of checks
is a FAIL before the race starts.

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
| base | runs | `CONFIG_CPU_FREQ_STAT=y`, `CONFIG_CPU_FREQ_GOV_USERSPACE=y`, `CONFIG_ARM_QCOM_CPUFREQ_HW=y`, `CONFIG_QCOM_ICC_BWMON=m` (`defconfig`); `CONFIG_CPU_FREQ_THERMAL` defaults to y (`drivers/thermal/Kconfig`); `rtcwake` from `util-linux` (`packagegroup-qcom-test-pkgs`) |
| overlay | runs | as base |
| debug | runs | as base |
| RT | runs | as base; `rt.config` changes only preemption and RCU |
