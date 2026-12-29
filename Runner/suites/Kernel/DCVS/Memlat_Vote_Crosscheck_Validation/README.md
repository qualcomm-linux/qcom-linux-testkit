# Memlat_Vote_Crosscheck_Validation

Memory-latency (memlat) scaling moves the CPU caches and memory buses with
the CPUs. The suite finds the path the SoC uses (`Runner/utils/lib_memlat.sh`):

- SCMI memlat devfreq (`scmi-qcom-memlat-devfreq`, glymur, mahua, hamoa,
  purwa, kaanapali machine data): CPUCP firmware votes DDR, LLCC and DDR QoS;
  each bus is a devfreq device on the `remote` governor whose `cur_freq` is
  the firmware vote.
- CPU OPP bandwidth votes (`qcom-cpufreq-hw`): each CPUFreq policy votes the
  `opp-peak-kBps` of its current OPP on its L3 (epss-l3/osm-l3) and DDR
  interconnect paths, read from `interconnect_summary` as `cpuN` requests.

Cross-checks the votes against an independent view.

CPU OPP path: every policy with a `cpuN` consumer is pinned at up to
`MAX_OPPS` of its frequencies (lowest and highest included). At each one the
`cpuN` requests in `interconnect_summary` must equal the `opp-peak-kBps`
cells of that `opp-hz` in the device tree, an offered frequency without a
device-tree OPP is FAIL, and every node on the path must aggregate at least
the request. `scaling_cur_freq` below the pinned value is logged (thermal or
hardware limit). Policy ranges are restored.

SCMI devfreq path: trans_stat is reset, then idle, load and idle windows of
`WINDOW_MS` are sampled. The load runs on every online CPU: the devfreq
monitor runs from a deferrable timer on the CPU its work last ran on, and that
timer does not fire while the CPU idles. Every `cur_freq` must be a table frequency; the
trans_stat `*` frequency must match `cur_freq` (or the previous sample) in at
least `MIN_AGREEMENT`% of the load samples, and of the idle samples unless the
devfreq `timer` is `deferrable` (it does not fire on idle CPUs, so the idle
agreement is then only reported); Total transition must be at least the
changes sampled; the time(ms) column must add up to the time since the reset
(5%, at least 300 ms).

The latency-bound load is `stress-ng --randlist` (a randomly linked list
walked with `--verify`), else lmbench `lat_mem_rd`, pinned with `taskset`.

No memlat path on the SoC (no remote-governor devfreq device and no CPU node
with interconnects), or an unreadable debugfs on the CPU OPP path, is SKIP.
`CONFIG_SCMI_QCOM_MEMLAT_DEVFREQ` with an enabled SCMI `protocol@80` node but no
remote devfreq device, or CPU interconnects without a `cpuN` request, is FAIL.

## Usage

```sh
cd Runner/suites/Kernel/DCVS/Memlat_Vote_Crosscheck_Validation
./run.sh [options]
```

| LAVA param | Default | Meaning |
| --- | --- | --- |
| `MAX_OPPS` | 8 | CPU OPPs pinned per policy (cpu path) |
| `WINDOW_MS` | 4000 | Idle, load and idle window each (devfreq path) |
| `INTERVAL_MS` | 100 | Sampling interval (devfreq path) |
| `MIN_AGREEMENT` | 80 | Percent of samples where trans_stat matches cur_freq |
| `SIZE_MIB` | 64 | Pointer-chase buffer per worker, one worker per online CPU (devfreq path) |

Evidence is kept in a unique directory under `results/Memlat_Vote_Crosscheck_Validation` next to
`run.sh` and the LAVA result is `Memlat_Vote_Crosscheck_Validation.res`. Root is required.

SPDX-License-Identifier: BSD-3-Clause(C) Qualcomm Technologies, Inc. and/or its subsidiaries.
