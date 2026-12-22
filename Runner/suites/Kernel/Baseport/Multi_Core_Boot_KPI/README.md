# Multi-core boot KPI

Covers the bring-up KPI of PR46077 (multi-core boot). It times secondary CPU
bring-up from the kernel log timestamps of the current boot:

- `total_bringup_ms`: from `smp: Bringing up secondary CPUs ...` to
  `smp: Brought up N nodes, M CPUs` (the whole `smp_init()` bring-up).
- per-CPU `bringup_ms`: from the previous boot message (the start line for the
  first secondary) to `CPUn: Booted secondary processor`. arm64 brings CPUs up
  one at a time, so this is the time each CPU took.

```sh
cd Runner/suites/Kernel/Baseport/Multi_Core_Boot_KPI
./run.sh [--max-total-ms N] [--max-cpu-ms N]
cat Multi_Core_Boot_KPI.res
```

Without thresholds the suite reports the KPIs and passes when every present
CPU was brought up and timed. With `--max-total-ms` or `--max-cpu-ms` it also
fails a measurement above the limit. No default limit is set because the
expected time depends on the SoC, firmware and kernel configuration.

The KPIs are in `results/Multi_Core_Boot_KPI/multicore_boot_kpi.txt` and a
per-CPU table in `multicore_boot_kpi.tsv`. The suite SKIPs on non-arm64
targets, with `nosmp` or a `maxcpus=N` below the present CPU count, on a
single-CPU system, and when the log no longer reaches early boot or has no
timestamps (`CONFIG_PRINTK_TIME`). It fails when SMP bring-up did not bring up
every present CPU.
