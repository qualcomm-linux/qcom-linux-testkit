# CPU hotplug latency KPI

Covers the hotplug KPI of PR46077 (multi-core boot), next to the boot-time
bring-up KPI of `Multi_Core_Boot_KPI`. For every hot-pluggable CPU except
the boot CPU0 (see below), one at a time on an otherwise idle system, it
measures how long the write of 0 and of 1 to
`/sys/devices/system/cpu/cpuN/online` takes to return. The write is
synchronous: it returns after `kernel/cpu.c` ran every hotplug state, the
CPU left through PSCI `CPU_OFF` and `cpu_kill` saw it dead (offline), or the
CPU booted through PSCI `CPU_ON` and reached `CPUHP_ONLINE` (online).

```sh
cd Runner/suites/Kernel/Baseport/CPU_Hotplug_Latency_KPI
./run.sh [--samples N] [--warmup N] [--cpus LIST] [--include-boot-cpu 0|1] [--max-offline-ms X] [--max-online-ms X]
cat CPU_Hotplug_Latency_KPI.res
```

Each write runs in a bounded child shell that reads `date +%s%N` right before
and after it, so the timeout helper's polling is not measured. The same
timed write to a regular file is repeated 7 times first and its median (the
clock reads and shell overhead) is subtracted from every sample. Where
`sh` does not name the kernel's errno for a refused write (dash, BusyBox
ash), the write goes through `dd` so that an EBUSY is recognised; `dd` is
started before the clock and waits on a FIFO, and the clock starts once
`dd` holds the control open (GNU coreutils, BusyBox and uutils `dd`), so
only its write, exit and reaping are timed. If `dd` has not opened the
control after about 1 s, the shell's write is used. On an x86 host the
median calibration overhead with `/bin/sh` as dash is 1.7 ms (p10-p90
1.5-2.9 ms) against 1.5 ms (1.3-1.9 ms) with the shell's own write; where
`/bin/sh` is bash the shell's write is kept (1.9 ms). After
`--warmup` unmeasured cycles, `--samples` cycles are measured per CPU; every
cycle also checks the CPU left and rejoined the online mask and that a pinned
task runs on it again.

The boot CPU (CPU0) is not measured by default: a boot CPU that does not
come back online, or a kernel that panics bringing it online, takes the rest
of the boot with it. Measure it with `--include-boot-cpu 1` (LAVA
`INCLUDE_BOOT_CPU: "1"`) or a `--cpus` list that contains it. It is then
measured last, so it cannot stop the other CPUs being measured, every one of
its cycles is logged before each write, and when it stays offline the FAIL
line says so until reboot. `--include-boot-cpu 1` with a `--cpus` list
without CPU0 is ignored, and the log says so. The PASS line names the
measured CPUs and, by default, that CPU0 was not measured. Each CPU's
medians are logged as `[KPI-CPU]` as soon as that CPU is done, so they
survive a later crash.

The log and `results/CPU_Hotplug_Latency_KPI/cpu_hotplug_latency_kpi.tsv`
show the offline and online median/min/max in ms per CPU, per cluster
(`topology/cluster_id`, else the CPUFreq policy) and per CPUFreq policy,
which splits a DynamIQ cluster into its performance domains. `samples.tsv`
has every sample and `provenance.txt` the kernel, board, command line, CPUFreq and
cpuidle setup. Without limits the suite passes when every sample of every
CPU was measured; `--max-offline-ms` and `--max-online-ms` fail CPUs whose
median is above the limit. No default limit is set, the latency depends on
the SoC, firmware and kernel configuration. The suite needs root and
coreutils `date` (`%N`), and brings every CPU back online on exit.
