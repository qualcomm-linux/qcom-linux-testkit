# CPUFreq_Cooling_Cap_Validation

Functional suite for the CPUFreq cooling chain that thermal and LMh
mitigation rely on. Through each policy's `cpufreq-cpuN` cooling device it
checks, end to end: `cur_state` -> the cpufreq_cooling freq QoS maximum ->
`scaling_max_freq` -> the frequency the `performance` governor sets and the
hardware reports -> the CPU interconnect votes of qcom-cpufreq-hw.

```sh
cd Runner/suites/Kernel/DCVS/CPUFreq_Cooling_Cap_Validation
./run.sh [--policies "policy0 policy4"] [--max-states N] [--settle-ms N] [--time-budget S]
cat CPUFreq_Cooling_Cap_Validation.res
```

The runner needs root, works standalone and under LAVA, and writes
evidence to `./results/CPUFreq_Cooling_Cap_Validation/`.

## Sequence

For every cooling device of every selected policy:

1. SKIP when `cur_state` is not 0 (mitigation already active), another
   cpufreq cooling device of the policy is active, or a bound thermal zone
   is above its passive trip (`thermal_cdev_passive_zones_hot`): the
   thermal governor would override the states written, and
   `scaling_max_freq` would read a cap instead of the user limit.
2. Save the policy (`cpufreq_policy_save`), set the user `scaling_max_freq`
   to `cpuinfo_max_freq` once and read the reference maximum: any cap left
   below it is another freq QoS maximum, such as an SCMI firmware limit
   (`cpufreq_policy_saved_max_check`, which also keeps that cap from being
   restored as the user limit). Select the `performance` governor
   (`userspace` at the reference maximum as fallback).
3. For each state k (all, or `--max-states` spread over 1..`max_state`),
   write it, wait `--settle-ms` and read it back. A state the thermal
   framework replaced is logged, not judged.
4. Write the invalid states `max_state+1`, `abc` and `-1`.
5. Write state 0, then restore the policy through
   `cpufreq_saved_policies_restore`, which writes a limit back only while
   it reads the value this run left.

## Checks

- `scaling_max_freq` is the lower of the reference maximum and the k-th
  table frequency from the top (`get_state_freq()`, boost entries included when
  boost is on);
- under `performance`, `scaling_cur_freq` is the highest table frequency at
  or below the cap, and `cpuinfo_cur_freq` does not exceed it;
- on qcom-cpufreq-hw with interconnect debugfs and DT OPP peaks, the CPU
  votes in `interconnect_summary` are the `opp-peak-kBps` of the capped OPP;
- writing `cpuinfo_max_freq` to `scaling_max_freq` does not lift the cap;
- the invalid states return `Invalid argument` and leave `cur_state`
  unchanged (`thermal_sysfs.c cur_state_store()`);
- state 0 gives `scaling_max_freq` its reference maximum back;
- `stats/total_trans` of the cooling device grew by at least the number of
  accepted writes;
- the kernel log of the run has no cpufreq fault.

## Known product defects

- qualcomm-linux/kernel#1793 (rb3gen2 `cpuinfo_cur_freq` above the cap
  on policy4 and policy7) and qualcomm-linux/kernel#1764 (sm8750
  frequency not applied) are named in the FAIL lines they cause, on their
  SoC only (`cpufreq_known_defect_note`).
- rb1 (qcm2290) has no CPU cooling device: its CPU DT nodes lack
  `#cooling-cells`, so the run is SKIP and says so.

## Parameters

| YAML | Option | Default |
|---|---|---|
| `CPUFREQ_POLICIES` | `--policies` | every policy |
| `COOLING_MAX_STATES` | `--max-states` | 0 (every state) |
| `COOLING_SETTLE_MS` | `--settle-ms` | 300 |
| `COOLING_TIME_BUDGET` | `--time-budget` | 600 |

A state that no longer fits `--time-budget` is not started; the cut is a FAIL.
