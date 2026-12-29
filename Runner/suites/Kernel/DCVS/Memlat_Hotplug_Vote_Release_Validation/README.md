# Memlat_Hotplug_Vote_Release_Validation

Memory-latency (memlat) scaling moves the CPU caches and memory buses with
the CPUs. The suite finds the path the SoC uses (`Runner/utils/lib_memlat.sh`):

- SCMI memlat devfreq (`scmi-qcom-memlat-devfreq`, glymur, mahua, hamoa,
  purwa, kaanapali machine data): CPUCP firmware votes DDR, LLCC and DDR QoS;
  each bus is a devfreq device on the `remote` governor whose `cur_freq` is
  the firmware vote.
- CPU OPP bandwidth votes (`qcom-cpufreq-hw`): each CPUFreq policy votes the
  `opp-peak-kBps` of its current OPP on its L3 (epss-l3/osm-l3) and DDR
  interconnect paths, read from `interconnect_summary` as `cpuN` requests.

Votes across CPU hotplug. Only policies whose CPUs are all hotpluggable,
without CPU0, are cycled; none is SKIP. Per cycle: a baseline (CPU OPP path:
every policy capped at `cpuinfo_min_freq`, since an idle CPU keeps its last
frequency and vote; devfreq path: idle); a control load stopped with the
cluster online (CPU OPP path: reported only); then the load runs again, is
stopped and the whole cluster is taken offline at once: every vote the load
raised must fall to the baseline within `RELEASE_TIMEOUT_MS` (devfreq path:
every vote that fell in the control). A vote that stays up only while the cluster is offline is
FAIL (qcom-cpufreq-hw has no offline bandwidth release, or the memlat firmware
still counts the offline CPUs). The cluster is brought back (CPU OPP path: capped baseline
again) and the load must raise every vote above the baseline again. A CPU that cannot go offline or online is FAIL; every
CPU is restored on exit. Hotplug faults in the kernel log are FAIL.

The latency-bound load is `stress-ng --randlist` (a randomly linked list
walked with `--verify`), else lmbench `lat_mem_rd`, pinned with `taskset`.

No memlat path on the SoC (no remote-governor devfreq device and no CPU node
with interconnects), or an unreadable debugfs on the CPU OPP path, is SKIP.
`CONFIG_SCMI_QCOM_MEMLAT_DEVFREQ` with an enabled SCMI `protocol@80` node but no
remote devfreq device, or CPU interconnects without a `cpuN` request, is FAIL.

## Usage

```sh
cd Runner/suites/Kernel/DCVS/Memlat_Hotplug_Vote_Release_Validation
./run.sh [options]
```

| LAVA param | Default | Meaning |
| --- | --- | --- |
| `CYCLES` | 3 | Offline/online cycles per policy |
| `LOAD_MS` | 3000 | Load window |
| `RELEASE_TIMEOUT_MS` | 5000 | Time allowed for the votes to fall back |
| `INTERVAL_MS` | 100 | Vote sampling interval |
| `SIZE_MIB` | 64 | Pointer-chase buffer |

Evidence is kept in a unique directory under `results/Memlat_Hotplug_Vote_Release_Validation` next to
`run.sh` and the LAVA result is `Memlat_Hotplug_Vote_Release_Validation.res`. Root is required.

SPDX-License-Identifier: BSD-3-Clause(C) Qualcomm Technologies, Inc. and/or its subsidiaries.
