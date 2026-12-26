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
   ones judged; when none did, the resume cannot be judged and the run is
   SKIP.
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
  failure line, and with neither the cycle is SKIP, not FAIL; the kernel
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
