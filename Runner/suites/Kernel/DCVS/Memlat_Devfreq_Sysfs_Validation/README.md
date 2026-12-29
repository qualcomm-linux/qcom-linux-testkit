# Memlat_Devfreq_Sysfs_Validation

Memory-latency (memlat) scaling moves the CPU caches and memory buses with
the CPUs. The suite finds the path the SoC uses (`Runner/utils/lib_memlat.sh`):

- SCMI memlat devfreq (`scmi-qcom-memlat-devfreq`, glymur, mahua, hamoa,
  purwa, kaanapali machine data): CPUCP firmware votes DDR, LLCC and DDR QoS;
  each bus is a devfreq device on the `remote` governor whose `cur_freq` is
  the firmware vote.
- CPU OPP bandwidth votes (`qcom-cpufreq-hw`): each CPUFreq policy votes the
  `opp-peak-kBps` of its current OPP on its L3 (epss-l3/osm-l3) and DDR
  interconnect paths, read from `interconnect_summary` as `cpuN` requests.

Functional validation of the SCMI memlat devfreq sysfs interface, per device
(ddr, llcc, ddr-qos). Before any write the governor, `polling_interval`,
`timer`, `min_freq` and `max_freq` are recorded and the monitor must
already track the firmware vote under load (baseline); at the end every one of
those fields must read its recorded value. Each load window traces
`devfreq:devfreq_monitor` and `devfreq:devfreq_frequency` in a private
tracefs instance, so a tracking FAIL says whether the monitor work ran.

1. all devfreq and remote-governor attributes readable;
2. `governor` and `available_governors` both `remote` (immutable governor);
3. `available_frequencies` strictly ascending, `cur_freq` a table frequency,
   `min_freq`/`max_freq` the table range with no user limit;
4. `trans_stat` parses: rows list the table, one `*` row, Total transition
   equals the table sum with no self-transitions; an empty `trans_stat`
   (devfreq could not update its statistics) is FAIL; the header must list
   the frequencies as separate columns (devfreq prints them as `%10lu`, so
   10-digit Hz values run together; FAIL with the table as read);
5. switching to performance, powersave, simple_ondemand, userspace and
   passive is rejected with `Invalid argument` and the governor stays;
   rewriting `remote` is accepted;
6. malformed `min_freq`, `max_freq`, `polling_interval`, `timer` and
   `trans_stat` writes are rejected with `Invalid argument` and the value kept;
7. `polling_interval` write, read back and restore; valid `timer` value;
8. `trans_stat` reset to 0.

Then, `CYCLES` times for all devices: `polling_interval` doubled and
restored, and `trans_stat` must keep counting the vote changes under load
(a focused check for a monitor that stops after the interval write).

Repeated `CYCLES` times with all devices: trans_stat counts the vote changes
under a pointer-chase load on every online CPU (the deferrable devfreq timer
does not fire on an idle CPU, so a partial load can stall the monitor); `polling_interval` 0 freezes trans_stat while `cur_freq` moves;
restoring it resumes tracking; switching `timer` and back keeps the governor
and the table. A case whose firmware vote does not move under load is SKIP for
that case. SoCs on the CPU OPP path are SKIP.

The latency-bound load is `stress-ng --randlist` (a randomly linked list
walked with `--verify`), else lmbench `lat_mem_rd`, pinned with `taskset`.

No memlat path on the SoC (no remote-governor devfreq device and no CPU node
with interconnects), or an unreadable debugfs on the CPU OPP path, is SKIP.
`CONFIG_SCMI_QCOM_MEMLAT_DEVFREQ` with an enabled SCMI `protocol@80` node but no
remote devfreq device, or CPU interconnects without a `cpuN` request, is FAIL.

## Usage

```sh
cd Runner/suites/Kernel/DCVS/Memlat_Devfreq_Sysfs_Validation
./run.sh [options]
```

| LAVA param | Default | Meaning |
| --- | --- | --- |
| `CYCLES` | 3 | Repetitions of each lifecycle transition |
| `LOAD_MS` | 4000 | Pointer-chase load window that moves the vote |
| `SIZE_MIB` | 64 | Pointer-chase buffer per worker, one worker per online CPU |

Evidence is kept in a unique directory under `results/Memlat_Devfreq_Sysfs_Validation` next to
`run.sh` and the LAVA result is `Memlat_Devfreq_Sysfs_Validation.res`. Root is required.

SPDX-License-Identifier: BSD-3-Clause(C) Qualcomm Technologies, Inc. and/or its subsidiaries.
