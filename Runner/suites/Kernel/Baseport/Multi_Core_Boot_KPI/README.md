# Multi-core boot KPI

Covers the bring-up KPI of PR46077 (multi-core boot). It times secondary CPU
bring-up from the kernel printk timestamps of the current boot:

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

The timestamps come from `dmesg` while it still holds the boot banner, and
otherwise from the printk time journald stores with each kernel record
(`_SOURCE_BOOTTIME_TIMESTAMP`, or `_SOURCE_MONOTONIC_TIMESTAMP` on older
systemd). `journalctl -o short-monotonic` is not used: it prints when journald
received each message, which squeezes the whole bring-up into well under a
millisecond. The selected source is printed and saved as `log_source`.

The KPIs are in `results/Multi_Core_Boot_KPI/multicore_boot_kpi.txt` and a
per-CPU table in `multicore_boot_kpi.tsv`. The suite SKIPs on non-arm64
targets, with `nosmp` or a `maxcpus=N` below the present CPU count, on a
single-CPU system, when neither dmesg nor the journal has a timestamped boot
banner (the dmesg ring buffer has wrapped and there is no journal, or busybox
dmesg without `CONFIG_PRINTK_TIME`), and when the boot banner is stamped later
than 1 s, which means the log does not carry printk times. It fails when SMP
bring-up did not bring up every present CPU.
