# Memlat_Cluster_Load_Concurrency

Memory-latency (memlat) scaling moves the CPU caches and memory buses with
the CPUs. The suite finds the path the SoC uses (`Runner/utils/lib_memlat.sh`):

- SCMI memlat devfreq (`scmi-qcom-memlat-devfreq`, glymur, mahua, hamoa,
  purwa, kaanapali machine data): CPUCP firmware votes DDR, LLCC and DDR QoS;
  each bus is a devfreq device on the `remote` governor whose `cur_freq` is
  the firmware vote.
- CPU OPP bandwidth votes (`qcom-cpufreq-hw`): each CPUFreq policy votes the
  `opp-peak-kBps` of its current OPP on its L3 (epss-l3/osm-l3) and DDR
  interconnect paths, read from `interconnect_summary` as `cpuN` requests.

Concurrency of latency-bound loads on several clusters. Phases: idle (every
policy capped at `cpuinfo_min_freq`, then released); each
policy loaded alone; every policy loaded at once; every policy loaded with an
added bandwidth worker on a second CPU of the cluster (mixed). A vote that one
cluster raises must be above idle with all clusters loaded and must not fall
below its single-cluster level in the concurrent and mixed phases (a policy
held down by a thermal `scaling_max_freq` cap turns that into a warning).
On the CPU OPP path every sample also checks that each interconnect node
aggregates at least the largest `cpuN` request on it. Fewer than two policies
or no `taskset` is SKIP.

The latency-bound load is `stress-ng --randlist` (a randomly linked list
walked with `--verify`), else lmbench `lat_mem_rd`, pinned with `taskset`.

No memlat path on the SoC (no remote-governor devfreq device and no CPU node
with interconnects), or an unreadable debugfs on the CPU OPP path, is SKIP.
`CONFIG_SCMI_QCOM_MEMLAT_DEVFREQ` with an enabled SCMI `protocol@80` node but no
remote devfreq device, or CPU interconnects without a `cpuN` request, is FAIL.

## Usage

```sh
cd Runner/suites/Kernel/DCVS/Memlat_Cluster_Load_Concurrency
./run.sh [options]
```

| LAVA param | Default | Meaning |
| --- | --- | --- |
| `LOAD_MS` | 5000 | Sampling window of each load phase |
| `INTERVAL_MS` | 100 | Vote sampling interval |
| `SIZE_MIB` | 64 | Buffer per load worker |

Evidence is kept in a unique directory under `results/Memlat_Cluster_Load_Concurrency` next to
`run.sh` and the LAVA result is `Memlat_Cluster_Load_Concurrency.res`. Root is required.

SPDX-License-Identifier: BSD-3-Clause(C) Qualcomm Technologies, Inc. and/or its subsidiaries.
