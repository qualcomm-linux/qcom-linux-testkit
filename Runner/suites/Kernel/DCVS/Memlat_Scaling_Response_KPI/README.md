# Memlat_Scaling_Response_KPI

Memory-latency (memlat) scaling moves the CPU caches and memory buses with
the CPUs. The suite finds the path the SoC uses (`Runner/utils/lib_memlat.sh`):

- SCMI memlat devfreq (`scmi-qcom-memlat-devfreq`, glymur, mahua, hamoa,
  purwa, kaanapali machine data): CPUCP firmware votes DDR, LLCC and DDR QoS;
  each bus is a devfreq device on the `remote` governor whose `cur_freq` is
  the firmware vote.
- CPU OPP bandwidth votes (`qcom-cpufreq-hw`): each CPUFreq policy votes the
  `opp-peak-kBps` of its current OPP on its L3 (epss-l3/osm-l3) and DDR
  interconnect paths, read from `interconnect_summary` as `cpuN` requests.

KPI for the memlat scaling response. For every CPUFreq policy, `SAMPLES`
times: an idle baseline with every policy capped at `cpuinfo_min_freq`
(CPUFreq does not lower an idle CPU's frequency until it runs again, so an
uncapped idle vote can sit at the top OPP), then the cap is released and one
pointer-chase worker pinned to the policy's first CPU runs for `LOAD_MS`,
then a `DROP_MS` window after it stops, uncapped. Per vote it reports
the idle level, the steady level (median of the second half of the load), the
ramp time from load start to 90% of the rise and the drop time from load stop
to within 10% of idle, as median/min/max in `kpi-summary.txt` (raw rows in
`kpi.tsv`).

A vote is responsive when it rose in at least half of the samples. On the CPU
OPP path every policy must raise its own `cpuN` vote; on the devfreq path at
least one bus must respond. Optional `MAX_RAMP_MS` / `MAX_DROP_MS` goals fail
a responsive vote whose median exceeds them; a vote that never drops back is
reported as a warning with its samples. A failed load worker or kernel
memlat/CPUFreq/interconnect errors are FAIL; no load tool or no `taskset` is
SKIP.

The latency-bound load is `stress-ng --randlist` (a randomly linked list
walked with `--verify`), else lmbench `lat_mem_rd`, pinned with `taskset`.

No memlat path on the SoC (no remote-governor devfreq device and no CPU node
with interconnects), or an unreadable debugfs on the CPU OPP path, is SKIP.
`CONFIG_SCMI_QCOM_MEMLAT_DEVFREQ` with an enabled SCMI `protocol@80` node but no
remote devfreq device, or CPU interconnects without a `cpuN` request, is FAIL.

## Usage

```sh
cd Runner/suites/Kernel/DCVS/Memlat_Scaling_Response_KPI
./run.sh [options]
```

| LAVA param | Default | Meaning |
| --- | --- | --- |
| `SAMPLES` | 5 | Measurements per CPUFreq policy, 3 to 50 |
| `IDLE_MS` | 1500 | Idle sampling before each load |
| `LOAD_MS` | 4000 | Load window |
| `DROP_MS` | 4000 | Sampling window after the load stops |
| `INTERVAL_MS` | 50 | Vote sampling interval |
| `SIZE_MIB` | 64 | Pointer-chase buffer per worker |
| `MAX_RAMP_MS` | unset | Optional goal for the median ramp time |
| `MAX_DROP_MS` | unset | Optional goal for the median drop time |

Evidence is kept in a unique directory under `results/Memlat_Scaling_Response_KPI` next to
`run.sh` and the LAVA result is `Memlat_Scaling_Response_KPI.res`. Root is required.

SPDX-License-Identifier: BSD-3-Clause(C) Qualcomm Technologies, Inc. and/or its subsidiaries.
