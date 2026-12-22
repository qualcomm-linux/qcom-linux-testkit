# CPU hotplug latency KPI

Covers the hotplug KPI of PR46077 (multi-core boot), next to the boot-time
bring-up KPI of `Multi_Core_Boot_KPI`. For every hot-pluggable CPU, one at a
time on an otherwise idle system, it measures how long the write of 0 and of
1 to `/sys/devices/system/cpu/cpuN/online` takes to return. The write is
synchronous: it returns after `kernel/cpu.c` ran every hotplug state, the
CPU left through PSCI `CPU_OFF` and `cpu_kill` saw it dead (offline), or the
CPU booted through PSCI `CPU_ON` and reached `CPUHP_ONLINE` (online).

```sh
cd Runner/suites/Kernel/Baseport/CPU_Hotplug_Latency_KPI
./run.sh [--samples N] [--warmup N] [--cpus LIST] [--max-offline-ms X] [--max-online-ms X]
cat CPU_Hotplug_Latency_KPI.res
```

Each write runs in a bounded child shell that reads `date +%s%N` right before
and after it, so the timeout helper's polling is not measured. The same
timed write to a regular file is repeated 7 times first and its median (the
clock reads and shell overhead) is subtracted from every sample. After
`--warmup` unmeasured cycles, `--samples` cycles are measured per CPU; every
cycle also checks the CPU left and rejoined the online mask and that a pinned
task runs on it again.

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
