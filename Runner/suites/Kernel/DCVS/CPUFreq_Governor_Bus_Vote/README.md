# CPUFreq_Governor_Bus_Vote

Checks that every online CPU cluster keeps a non-zero interconnect request
under each CPUFreq governor and that the request follows the governor.
Base build; needs debugfs. It complements `CPUFreq_Bus_Vote_Validation`,
which pins frequencies through the min/max limits and SKIPs when the CPU OPP
table has no `opp-peak-kBps`.

## Vote providers

- `qcom-cpufreq-hw` with `opp-peak-kBps` in the CPU OPP table:
  `qcom_cpufreq_hw_target_index()` -> `qcom_cpufreq_set_bw()` ->
  `dev_pm_opp_set_opp()` votes the OPP peak, shown as consumer `cpu<N>` in
  `/sys/kernel/debug/interconnect/interconnect_summary`.
  `qcom_cpufreq_hw_fast_switch()` (schedutil) casts no vote.
- Clusters without `opp-peak-kBps` (for example Eliza) vote only through a
  CPU `qcom-bwmon` (LLCC monitors are excluded). The monitor votes from
  measured traffic (`bwmon_intr_thread`), so a pinned memory load (`dd`)
  runs on the cluster while its votes are read.

## Method and verdict

Per policy, in `--governors` order (default performance, userspace,
schedutil; userspace at the policy maximum and minimum), limits are reset to
the original ones, the governor selected, the votes read.

- `opp` cluster: every step needs a non-zero vote. performance and
  userspace use `target_index`, so the vote must equal the `opp-peak-kBps`
  of the pinned OPP (the highest OPP for performance and userspace@max).
  schedutil must show a non-zero vote that is the peak of one OPP (it keeps
  the last vote, so keep it after the other governors).
- `bwmon` cluster: at least one non-zero CPU-monitor vote under some
  governor, otherwise FAIL. The monitor is not attributable to one cluster,
  so all CPU monitors are read.
- Governors, limits and the userspace setspeed are restored (FAIL if not).
- Kernel faults attributed to interconnect/bwmon/cpufreq: FAIL.
- SKIP: debugfs interconnect summary unreadable, or no `cpu<N>` request with
  `opp-peak-kBps` and no CPU qcom-bwmon bound at all (the reason is logged).
- A governor missing from `scaling_available_governors` is logged and not
  exercised.

Every step is printed as `[VOTE] policyN governor runs kHz: votes ...
expected ... -> verdict`, followed by the full table.

## Standalone usage

```sh
./run.sh [--governors "performance userspace schedutil"] [--settle-ms 300] [--load-ms 1500]
```

LAVA parameters: `GOVERNORS`, `SETTLE_MS`, `LOAD_MS` (same defaults).
Result: `CPUFreq_Governor_Bus_Vote.res`; evidence under
`results/CPUFreq_Governor_Bus_Vote/run-*` (OPP tables, one summary snapshot per
step, `votes.tbl`). Root is required.

Governor tracking (the vote follows the pinned OPP) is verified only for clusters
whose OPP table has `opp-peak-kBps`. On `bwmon` clusters the vote is traffic
driven, so only a non-zero CPU monitor vote is asserted.
