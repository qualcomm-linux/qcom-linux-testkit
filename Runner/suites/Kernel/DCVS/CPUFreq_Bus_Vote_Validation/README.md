# CPUFreq_Bus_Vote_Validation

Validates the CPU-to-memory (and L3) bandwidth votes that CPU DVFS casts on
SoCs whose CPU OPP tables carry `opp-peak-kBps`, for example QCS6490 and
QCS8300.

When the CPU OPP table is in the device tree, `qcom-cpufreq-hw` attaches the
CPU's interconnect paths (`dev_pm_opp_of_find_icc_paths()`). Every frequency
change then runs `qcom_cpufreq_set_bw()`, which sets the bandwidth of that
OPP with `dev_pm_opp_set_opp()`. That is the user-visible CPU-bus ABI next to
`qcom-bwmon`: `scaling_min_freq` and `scaling_max_freq` decide the bandwidth
the CPUs request. Upstream CPU-bus DCVS has no devfreq device; the memlat
devfreq ABI belongs to the Cache/CCI DCVS suites.

## Method

For every CPUFreq policy whose CPU has requests in `interconnect_summary`,
the suite pins the policy (`scaling_min_freq` = `scaling_max_freq`, written
by `cpufreq_set_limits` of `lib_performance.sh` in an order the kernel
accepts) to up to `STEPS` frequencies spread from the lowest to the highest
of `scaling_available_frequencies`. Boost frequencies are included only while
boost is enabled, because with boost off the kernel clamps a write of one to
the highest non-boost frequency. At each step the frequency is read back from
both limits; a clamped request is pinned once more at the frequency the
maximum read back, logged and judged there, and limits that do not read back
equal FAIL that step. The suite compares the peak of every request of
`cpu<N>` with the `opp-peak-kBps` cells of that OPP in the device-tree
table. It then restores the limits and checks that the governor's votes are
the peaks of one OPP.

Each step is logged to the console: the pinned and running frequencies, the
vote on every node of the path, and the expected peaks.

## Verdict

- A vote that is not the peak of the read-back OPP: FAIL.
- A highest vote that falls while the frequency rises: FAIL.
- A CPU table with `opp-peak-kBps` but no request in `interconnect_summary`:
  FAIL.
- Limits that cannot be restored: FAIL.
- No CPU table with `opp-peak-kBps`, because the SoC votes CPU bandwidth
  only through `qcom-bwmon`: SKIP.

## Requirements

- debugfs on `/sys/kernel/debug` (`CONFIG_DEBUG_FS`, `CONFIG_INTERCONNECT`).
- `qcom-cpufreq-hw` with a device-tree CPU OPP table carrying
  `opp-peak-kBps`.
- Root.

## Usage

```sh
./run.sh [--steps 4] [--settle-ms 300]
```

LAVA parameters: `STEPS`, `SETTLE_MS`.

## Results

Evidence is kept under `results/<suite>/run-*` next to `run.sh`:

- the OPP tables (`opp-cpu<N>.txt`);
- one `interconnect_summary` snapshot per step;
- the saved limits.
