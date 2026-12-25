# BWMON_Suspend_Resume_Validation

Functional suite for the Qualcomm bandwidth monitors (qcom-bwmon,
`drivers/soc/qcom/icc-bwmon.c`) across system suspend. **It suspends the
board**: run it on a dedicated board, in an isolated (fresh boot) LAVA job.

The driver has no PM callbacks of its own: its shared threaded interrupt
is disabled by the PM core across suspend and enabled again on resume, and
nothing reprograms a monitor that lost its configuration in a deep suspend.
This suite checks that every monitor still samples traffic and interrupts
after resume, the evidence that it keeps voting the CPU and LLCC
bandwidth. The CPU DCVS state across suspend is checked by
`DCVS_Suspend_Resume_Restore_Validation`.

```sh
cd Runner/suites/Kernel/DCVS/BWMON_Suspend_Resume_Validation
./run.sh [--cycles N] [--sleep S] [--modes "s2idle deep"] [--rtc /dev/rtc0]
         [--load-s S] [--time-budget S]
cat BWMON_Suspend_Resume_Validation.res
```

The runner needs root and works the same standalone (from a serial shell)
and under LAVA: it suspends and wakes itself through an RTC alarm
(`rtcwake`, or `wakealarm` and `/sys/power/state` when the image has no
`rtcwake`), so it needs no controller or network. Evidence goes to
`./results/BWMON_Suspend_Resume_Validation/`. `mem_sleep` is restored
and the memory load stopped on exit or a signal.

## Sequence

1. SKIP when no bandwidth monitor is bound to qcom-bwmon
   (`bwmon_bound_devices`; nodes that did not bind are logged and left to
   `QCOM_BWMON_Validation`), `/sys/power/state` offers no `mem`,
   `/sys/power/pm_test` selects a test level, or no RTC has an alarm.
2. Reference: run `--load-s` seconds of memory bandwidth load on every
   online CPU and record the interrupts of each bwmon interrupt line
   (`bwmon_load_irq_delta`). The lines that fired at least 3 times are the
   ones judged; when none did, the monitors did not answer the load and
   the run is FAIL (raise `--load-s`; BWMON_OPP_Vote_Validation checks the
   load response).
3. For each `mem_sleep` variant (`--modes`, default every one of `s2idle`
   and `deep` offered), run `--cycles` suspend cycles of `--sleep` seconds
   (`suspend_rtc_wake_cycle_checked`), and after every resume the same load
   window.

## Checks

After every cycle:

- the suspend returned without error, `suspend_stats/success` grew by one
  and no readable failure counter moved (`/sys/power/suspend_stats`, else
  `/sys/kernel/debug/suspend_stats`); without a readable counter, the
  cycle's kernel log has `PM: suspend entry` and `PM: suspend exit` and no
  failure line, and with neither nothing shows the cycle completed: FAIL; the kernel
  logged the requested variant (`PM: suspend entry (<mode>)`);
- every bwmon interrupt line that fired at least 3 times under the
  reference load fires again under the same load;
- the kernel log from the suspend to the end of the load window after it
  has no fault block attributed to qcom-bwmon (`kernel_fault_report`), so
  a fault on the first bwmon interrupts after resume is caught; faults of
  other drivers are logged, not counted.

The kernel log of the reference load window is checked the same way: a
qcom-bwmon fault there fails the run even when no line fired often enough
to judge the resume.

## Parameters

| YAML | Option | Default |
|---|---|---|
| `BWSR_CYCLES` | `--cycles` | 2 |
| `BWSR_SLEEP_S` | `--sleep` | 10 |
| `BWSR_MODES` | `--modes` | auto |
| `BWSR_RTC` | `--rtc` | auto |
| `BWSR_LOAD_S` | `--load-s` | 4 |
| `BWSR_TIME_BUDGET` | `--time-budget` | 600 |

The cycles must fit `--time-budget` at about `--sleep` + `--load-s` + 55 s
each; a run that does not fit fails before suspending, and a cycle that no
longer fits is not started (FAIL naming the cut).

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
