# DCVS_Suspend_Resume_Restore_Validation

Functional suite for CPU DCVS across system suspend. **It suspends the
board**: run it on a dedicated board, in an isolated (fresh boot) LAVA job.

`cpufreq_suspend()` stops every governor, and deep suspend also takes the
non-boot CPUs offline. On resume the governors restart from what the core
holds; a driver `->get()` that reads another frequency moves
`policy->cur`, and with it the userspace request
(`cpufreq_start_governor()`, `cpufreq_verify_current_freq()`). This suite
checks that DCVS state comes back unchanged.

```sh
cd Runner/suites/Kernel/DCVS/DCVS_Suspend_Resume_Restore_Validation
./run.sh [--cycles N] [--sleep S] [--modes "s2idle deep"] [--rtc /dev/rtc0]
         [--time-budget S]
cat DCVS_Suspend_Resume_Restore_Validation.res
```

The runner needs root and works the same standalone (from a serial shell)
and under LAVA: it suspends and wakes itself through an RTC alarm
(`rtcwake`, or `wakealarm` and `/sys/power/state` when the image has no
`rtcwake`), so it needs no controller or network. Evidence goes to
`./results/DCVS_Suspend_Resume_Restore_Validation/`. Policies and
`mem_sleep` are restored on exit or a signal: each policy is saved with
`cpufreq_policy_save` and restored with `cpufreq_saved_policies_restore`,
which writes a limit back only while it reads the value this run left. The
bandwidth monitors after resume are checked by
`BWMON_Suspend_Resume_Validation`.

## Sequence

1. SKIP when `/sys/power/state` offers no `mem`, `/sys/power/pm_test`
   selects a test level, or no RTC has an alarm.
2. Pin every policy at its mid-table frequency: `userspace` with
   `scaling_setspeed`, else `performance` with `scaling_max_freq`. A policy
   capped by active cooling is left out. The user maximum goes to
   `cpuinfo_max_freq` first, so a saved maximum that another freq QoS cap
   held (an SCMI firmware limit) is not restored as the user limit
   (`cpufreq_policy_saved_max_check`). With such a cap the pin is the
   middle of the frequencies at or below it, and the restore accepts a
   maximum the cap still holds.
3. For each `mem_sleep` variant (`--modes`, default every one of `s2idle`
   and `deep` offered), run `--cycles` suspend cycles of `--sleep` seconds.
4. Restore.

## Checks

After every cycle:

- the suspend returned without error, `suspend_stats/success` grew by one
  and no readable failure counter moved (`/sys/power/suspend_stats`, else
  `/sys/kernel/debug/suspend_stats`); without a readable counter, the
  cycle's kernel log has `PM: suspend entry` and `PM: suspend exit` and no
  failure line, and with neither nothing shows the cycle completed: FAIL; the kernel
  logged the requested variant (`PM: suspend entry (<mode>)`);
- every pinned policy has the same governor, limits, `scaling_setspeed`,
  boost and `scaling_cur_freq` as before the first suspend
  (`cpufreq_policy_state`);
- `stats/total_trans` and `stats/time_in_state` never fell;
- with qcom-cpufreq-hw, interconnect debugfs and DT OPP peaks, the CPU
  votes match the OPP of the frequency;
- the kernel log of the cycle has no cpufreq driver error
  (`cpufreq_kernel_log_errors`), no CPU bring-up or teardown failure,
  lockup or RCU stall and no fault attributed to cpufreq or the CPU hotplug
  callbacks
  (`cpu_hotplug_fault_report`); a resume fault of another driver is logged
  as another fault, not counted.

devfreq `cur_freq` and governor are logged before and after as evidence
only.

## Known product defects

- qualcomm-linux/kernel#1764: on sm8750 (scmi-cpufreq) the frequency is not
  applied; a pin or restore mismatch on scmi names the issue.

## Parameters

| YAML | Option | Default |
|---|---|---|
| `SR_CYCLES` | `--cycles` | 3 |
| `SR_SLEEP_S` | `--sleep` | 10 |
| `SR_MODES` | `--modes` | auto |
| `SR_RTC` | `--rtc` | auto |
| `SR_TIME_BUDGET` | `--time-budget` | 900 |

The cycles must fit `--time-budget` at about `--sleep` + 40 s each; a run
that does not fit fails before suspending, and a cycle that no longer fits
is not started (FAIL naming the cut).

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
