# Memlat_Scaling_Stability

Memory-latency (memlat) scaling moves the CPU caches and memory buses with
the CPUs. The suite finds the path the SoC uses (`Runner/utils/lib_memlat.sh`):

- SCMI memlat devfreq (`scmi-qcom-memlat-devfreq`, glymur, mahua, hamoa,
  purwa, kaanapali machine data): CPUCP firmware votes DDR, LLCC and DDR QoS;
  each bus is a devfreq device on the `remote` governor whose `cur_freq` is
  the firmware vote.
- CPU OPP bandwidth votes (`qcom-cpufreq-hw`): each CPUFreq policy votes the
  `opp-peak-kBps` of its current OPP on its L3 (epss-l3/osm-l3) and DDR
  interconnect paths, read from `interconnect_summary` as `cpuN` requests.

Long stability loop. Each cycle takes the next policy in turn: CPUFreq capped
to its minimum for a baseline, released under a pinned pointer-chase load,
then capped again. Every vote that rose in the policy's first cycle must rise
above the baseline each cycle and return to it within `DROP_TIMEOUT_MS`; the
remote governor or the `cpuN` consumer must still be present. The baseline is
the median of the capped window and the rise is the median of the second half
of the load window, so samples that other system requests raise in a minority
of either window decide neither. A baseline that reached the load maximum is
logged as a warning with its sample count. The loop stops at the first failing
cycle and reports it. File handle, task, slab and kernel memory growth beyond
fixed limits and kernel faults on the scaling paths are FAIL. `cycles.tsv`
keeps one row per tracked vote and cycle, with the baseline median and max and
the load median and max.

The latency-bound load is `stress-ng --randlist` (a randomly linked list
walked with `--verify`), else lmbench `lat_mem_rd`, pinned with `taskset`.

No memlat path on the SoC (no remote-governor devfreq device and no CPU node
with interconnects), or an unreadable debugfs on the CPU OPP path, is SKIP.
`CONFIG_SCMI_QCOM_MEMLAT_DEVFREQ` with an enabled SCMI `protocol@80` node but no
remote devfreq device, or CPU interconnects without a `cpuN` request, is FAIL.

## Usage

```sh
cd Runner/suites/Kernel/DCVS/Memlat_Scaling_Stability
./run.sh [options]
```

| LAVA param | Default | Meaning |
| --- | --- | --- |
| `ITERATIONS` | 30 | Cycles to run, 0 for no limit |
| `DURATION` | 240 | Seconds to run, 0 for no limit; the first limit reached stops |
| `LOAD_MS` | 3000 | Load window per cycle |
| `DROP_TIMEOUT_MS` | 5000 | Time allowed to fall back to the baseline |
| `INTERVAL_MS` | 100 | Vote sampling interval |
| `SIZE_MIB` | 64 | Pointer-chase buffer |

Evidence is kept in a unique directory under `results/Memlat_Scaling_Stability` next to
`run.sh` and the LAVA result is `Memlat_Scaling_Stability.res`. Root is required.

SPDX-License-Identifier: BSD-3-Clause(C) Qualcomm Technologies, Inc. and/or its subsidiaries.
