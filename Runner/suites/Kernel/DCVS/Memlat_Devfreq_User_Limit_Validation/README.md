# Memlat_Devfreq_User_Limit_Validation

Memory-latency (memlat) scaling moves the CPU caches and memory buses with
the CPUs. The suite finds the path the SoC uses (`Runner/utils/lib_memlat.sh`):

- SCMI memlat devfreq (`scmi-qcom-memlat-devfreq`, glymur, mahua, hamoa,
  purwa, kaanapali machine data): CPUCP firmware votes DDR, LLCC and DDR QoS;
  each bus is a devfreq device on the `remote` governor whose `cur_freq` is
  the firmware vote.
- CPU OPP bandwidth votes (`qcom-cpufreq-hw`): each CPUFreq policy votes the
  `opp-peak-kBps` of its current OPP on its L3 (epss-l3/osm-l3) and DDR
  interconnect paths, read from `interconnect_summary` as `cpuN` requests.

User `min_freq`/`max_freq` limits of the SCMI memlat devfreq devices against
both views of the bus: the kernel view (`trans_stat` `*`, the clamped governor
result, `target_freq` is not readable on the remote governor) and the
firmware vote (`cur_freq`). The driver sends its limits to CPUCP only at
probe, so a limit may clamp the kernel view only; that is reported as FAIL.

Per cycle: `max_freq` at the lowest frequency under load (read back, kernel
view, firmware vote), release; `min_freq` at the highest frequency at idle,
release. Then conflicting limits (min must not exceed max), `max_freq` above
the table and `min_freq` 1 (clamped to the table), and a final release to the
table range. A limit that does not read back as written is FAIL (PM QoS keeps
user limits in kHz, so the 1/100 ddr-qos keys cannot be limited). When the
load never raises (or idle already holds) the vote, the enforcement case is
SKIP. All limits are released on exit. SoCs on the CPU OPP path are SKIP.

The latency-bound load is `stress-ng --randlist` (a randomly linked list
walked with `--verify`), else lmbench `lat_mem_rd`, pinned with `taskset`.

No memlat path on the SoC (no remote-governor devfreq device and no CPU node
with interconnects), or an unreadable debugfs on the CPU OPP path, is SKIP.
`CONFIG_SCMI_QCOM_MEMLAT_DEVFREQ` with an enabled SCMI `protocol@80` node but no
remote devfreq device, or CPU interconnects without a `cpuN` request, is FAIL.

## Usage

```sh
cd Runner/suites/Kernel/DCVS/Memlat_Devfreq_User_Limit_Validation
./run.sh [options]
```

| LAVA param | Default | Meaning |
| --- | --- | --- |
| `CYCLES` | 2 | Clamp and release repetitions |
| `LOAD_MS` | 4000 | Pointer-chase load window |
| `SIZE_MIB` | 64 | Pointer-chase buffer |

Evidence is kept in a unique directory under `results/Memlat_Devfreq_User_Limit_Validation` next to
`run.sh` and the LAVA result is `Memlat_Devfreq_User_Limit_Validation.res`. Root is required.

SPDX-License-Identifier: BSD-3-Clause(C) Qualcomm Technologies, Inc. and/or its subsidiaries.
