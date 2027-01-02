# CPUFreq_Policy_Hotplug_Persistence_Validation

Functional suite for what a CPUFreq policy keeps while all of its CPUs are
offline, and what it gets back when they return.

When the last CPU of a policy goes offline, the cpufreq core stops and
exits its governor and the policy becomes inactive: its sysfs directory
stays, and every attribute read or write answers EBUSY (`cpufreq.c`
`show()`/`store()`). The first CPU back restarts the governor that was set
(`last_governor`), with the user `scaling_min_freq`/`scaling_max_freq`
requests, which live in the policy; a per-policy `boost` setting is kept
while global boost is on, and `cpufreq_stats` is not recreated.

```sh
cd Runner/suites/Kernel/DCVS/CPUFreq_Policy_Hotplug_Persistence_Validation
./run.sh [--policies "policy4 policy7"] [--cycles N] [--settle-ms N]
         [--write-timeout S] [--time-budget S]
cat CPUFreq_Policy_Hotplug_Persistence_Validation.res
```

The runner needs root, works standalone and under LAVA, and writes
evidence to `./results/CPUFreq_Policy_Hotplug_Persistence_Validation/`.
Every CPU it takes offline is brought back online, and every policy is
restored, on exit or a signal. CPU0 is never taken offline.

## Sequence

For every policy whose CPUs can all go offline:

1. Save its governor, limits, userspace request and boost
   (`cpufreq_policy_save`); a policy with an active cpufreq cooling device
   is SKIP. The user maximum is first set to `cpuinfo_max_freq`, so a saved
   maximum that another freq QoS cap held (an SCMI firmware limit) is not
   restored as the user limit (`cpufreq_policy_saved_max_check`), and the
   restore accepts a maximum that cap still holds.
2. Set `performance` (`powersave` when it already runs `performance`),
   limits a quarter and three quarters up the table (up the frequencies at
   or below such a firmware cap; with fewer than two left the policy is
   SKIP with the cap evidence), and, when global boost is on, flip the
   per-policy `boost`.
3. For `--cycles` cycles, take its CPUs offline (highest first), probe it,
   bring them back (lowest first) and wait `--settle-ms`
   (`cpu_hotplug_timed_write_list`).
4. Restore the policy (`cpufreq_saved_policies_restore`, which writes a
   limit back only while it reads a value the run left).

## Checks

- while inactive the policy directory exists and reads of
  `scaling_governor`, `scaling_min_freq`, `scaling_max_freq`,
  `scaling_cur_freq`, `related_cpus` and `stats/total_trans`, and writes of
  the governor and limits, fail with `Device or resource busy`;
- after every online the governor, limits and boost are the ones set; a
  lower `scaling_max_freq` held by a cpufreq cooling device or a driver
  (firmware) cap that engaged during the cycles is logged with the caps,
  not judged;
- `scaling_cur_freq` is the governor target (the upper limit for
  `performance`, the lower for `powersave`), unless cooling holds it;
- `stats/total_trans` and `stats/time_in_state` never fall;
- with qcom-cpufreq-hw, interconnect debugfs and DT OPP peaks, the CPU
  votes in `interconnect_summary` match the OPP of the frequency;
- no CPU online/offline write is rejected (EBUSY included) or hangs, and
  the kernel log has no cpufreq driver error (`cpufreq_kernel_log_errors`),
  no CPU bring-up or teardown failure, lockup or RCU stall and no fault
  attributed to the hotplug callbacks or cpufreq
  (`cpu_hotplug_fault_report`; a driver fault from an
  interrupt on an idle CPU is logged, not counted).

A policy that holds CPU0 cannot become inactive: it is logged and left
alone (a SKIP line with `--policies`). When no selected policy was cycled,
for example on rb1/qcm2290 where every policy holds CPU0, the result is
SKIP whatever the kernel log shows, since the kernel log only judges what
the cycles did.

## Known product defects

- qualcomm-linux/kernel#1764: on sm8750 (scmi-cpufreq) the frequency is not
  applied; a `scaling_cur_freq` mismatch on scmi names the issue.

## Parameters

| YAML | Option | Default |
|---|---|---|
| `CPUFREQ_POLICIES` | `--policies` | every policy that can go wholly offline |
| `PERSIST_CYCLES` | `--cycles` | 3 |
| `PERSIST_SETTLE_MS` | `--settle-ms` | 500 |
| `PERSIST_WRITE_TIMEOUT` | `--write-timeout` | 20 |
| `PERSIST_TIME_BUDGET` | `--time-budget` | 600 |

A cycle that no longer fits `--time-budget` is not started; the cut is a FAIL.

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
