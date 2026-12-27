# CPUFreq_Effective_Frequency_Validation

Functional suite for CPU DCVS: for every CPUFreq policy it checks that a
frequency requested through the `userspace` governor is the frequency the
CPUs actually run, not only the value sysfs accepted.

```sh
cd Runner/suites/Kernel/DCVS/CPUFreq_Effective_Frequency_Validation
./run.sh [--policies "policy0 policy4"] [--opps N] [--samples N] [--work-ms N]
         [--tolerance-percent N] [--timeout S] [--time-budget S]
cat CPUFreq_Effective_Frequency_Validation.res
```

The runner needs root. It works the same standalone and under LAVA; results
go to `./CPUFreq_Effective_Frequency_Validation.res` and evidence to
`./results/CPUFreq_Effective_Frequency_Validation/` under the current
directory.

## Sequence

1. Save every policy that offers the `userspace` governor
   (`cpufreq_policy_save`), so all of them are put back on exit or on a
   signal by `cpufreq_saved_policies_restore`. A limit is written back only
   while it reads a value the run left there, so a cooling or firmware cap
   present at the start never becomes a user limit; a saved maximum that
   still holds once the user limit is widened (an SCMI firmware limit,
   which sysfs does not show) is restored as `cpuinfo_max_freq`
   (`cpufreq_policy_saved_max_check`). A policy with an
   active cpufreq cooling device at the save keeps its limits, and only
   table frequencies inside them are requested.
2. For each selected policy, pick `--opps` frequencies spread over its
   non-boost table (`scaling_boost_frequencies` removed), highest first.
   Every other policy is held at its lowest frequency, so a shared rail or
   L3 follows the policy under test. The measurement CPU is the last
   allowed CPU of the policy (logged), away from CPU0's interrupts.
3. Calibrate a pinned busy loop for `--work-ms` at the highest frequency.
   At each frequency f the loop runs that iteration count scaled by
   f/highest, so every run takes about `--work-ms` when the request is
   applied. Each loop run is bounded to twice the time the full count would
   take at the lowest frequency checked, and at least `--timeout`.
4. For every frequency:
   - request it (`scaling_setspeed`) and wait for two in-tolerance
     `cpuinfo_cur_freq` readings (`scaling_cur_freq` when
     `cpuinfo_cur_freq` is not usable), then take `--samples` readings; the
     tolerance is one table level (the larger gap to a neighbour);
   - read `cpuinfo_avg_freq` (arm64 AMU) while a pinned busy loop runs, when
     the kernel provides it;
   - run the timed loop `--samples` times, each time once with the
     calibrated iteration count and once with twice that count, and keep
     the best run of each. The loop time is the doubled run minus the single
     run, so the fixed cost of every timed run (starting the pinned shell,
     the closing `/proc/uptime` read) cancels out; the OPPS table prints
     both runs, that fixed cost (`fixed` = single run minus loop time) and
     the single run's iteration count (`iters`);
   - note whether a cooling device or `scaling_max_freq` holds the request
     (`cpufreq_policy_request_held`), and the LMh (`dcvsh-irq-N`) count.

## Checks

- every `cpuinfo_cur_freq` reading stays within
  `cpuinfo_min_freq..cpuinfo_max_freq`;
- every reading is within one table level of the request. The PASS names
  what the reading reflects (`cpufreq_policy_cur_source`): a hardware or
  firmware measurement (the LMh vote, another driver's `->get()`), or, for
  qcom-cpufreq-hw without LMh, the requested LUT entry read back, where the
  loop speed below is the evidence;
- the median `cpuinfo_avg_freq` is within `--tolerance-percent` of the
  request;
- the run time of the pinned loop, taken for the iteration count of the
  highest unthrottled frequency, relative to that frequency follows the
  frequency ratio within `--tolerance-percent`
  (`cpu_runtime_ratio_deviation`). This check does not trust any frequency
  the kernel reports.

A request held by cooling or limits is logged and not judged. A policy whose
every frequency was held by thermal or firmware limits (another owner) is
SKIP. A reference loop that ran under 20 cs was not measured and is FAIL;
raise `--work-ms`.
The kernel log of the run must have no cpufreq fault (`cpufreq_kernel_log_errors`).

## Known product defects

- qualcomm-linux/kernel#1763: on rb1 (qcm2290) `cpuinfo_cur_freq` reads
  above `cpuinfo_max_freq`; the range check FAILs and names the issue.
- qualcomm-linux/kernel#1793: on rb3gen2 (qcs6490) `cpuinfo_cur_freq`
  reads above the request on policy4 and policy7; the readback, loop speed
  and average checks FAIL and name the issue.
- qcom-cpufreq-hw reads the 300000 kHz GPLL0 row as 288000 kHz, its L
  value times the 19.2 MHz XO (seen on rb3gen2 policy0, recorded on
  [qualcomm-linux/kernel#1793](https://github.com/qualcomm-linux/kernel/issues/1793#issuecomment-8088296865));
  the range check FAILs and names the posted upstream fix "cpufreq:
  qcom-cpufreq-hw: report the GPLL0 row at its real frequency"
  (Message-Id
  `20261223-qcom-cpufreq-hw-fixes-v1-3-5ac11efbcc23@oss.qualcomm.com`).
- qualcomm-linux/kernel#1764: on sm8750 (scmi-cpufreq) the requested
  frequency is not applied; the readback check FAILs and names the issue.

The kernel#1763, #1793 and #1764 notes are printed only on their SoC and
for their symptom. The GPLL0 note is printed on any qcom-cpufreq-hw
policy whose reading is the request rounded down to a 19.2 MHz multiple,
since the fix covers SM8250, SM8350 and SC7280
(`cpufreq_known_defect_note`).

## Parameters

| YAML | Option | Default |
|---|---|---|
| `CPUFREQ_POLICIES` | `--policies` | every policy |
| `EFF_OPPS` | `--opps` | 8 |
| `EFF_SAMPLES` | `--samples` | 3 |
| `EFF_WORK_MS` | `--work-ms` | 800 |
| `EFF_TOLERANCE_PERCENT` | `--tolerance-percent` | 10 |
| `EFF_TIMEOUT` | `--timeout` | 10 (request and readback; a loop run gets at least its expected time) |
| `EFF_TIME_BUDGET` | `--time-budget` | 900 |

A frequency that no longer fits `--time-budget` is not started; the cut is
a FAIL naming the budget, so the run never reaches the LAVA job timeout.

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
