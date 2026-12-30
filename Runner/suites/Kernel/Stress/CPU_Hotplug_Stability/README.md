# CPU hotplug stability

Covers the stability level of PR46077 (multi-core boot): CPUs that booted
must keep working through repeated hotplug. Every iteration takes each
hot-pluggable CPU offline and back online through
`/sys/devices/system/cpu/cpuN/online` (`kernel/cpu.c`, arm64 PSCI
`cpu_disable`/`cpu_kill`, the `cpuidle-psci` hotplug callbacks).

```sh
cd Runner/suites/Kernel/Stress/CPU_Hotplug_Stability
./run.sh [--iterations N | --duration S] [--cpus LIST] [--include-boot-cpu 0|1] [--timeout S] [--idle-wait S]
cat CPU_Hotplug_Stability.res
```

With `--duration S` iterations repeat until S seconds have passed. `--timeout`
bounds the whole run and must be larger than the duration plus one iteration.
A duration that does not leave a margin of `--idle-wait` + 3 s per cycled CPU
below the timeout is rejected. A new iteration starts only when the time left
covers the longest iteration so far plus that margin; when that stops the run
before the duration, the PASS line says so. When the timeout is reached after
the duration has passed, the run ends there without a FAIL.

By default the boot CPU (CPU0) is not cycled, and the PASS line says so. A
boot CPU that does not come back online, or panics doing so, leaves every
later suite in the same boot running without it, so `--include-boot-cpu 1`
(YAML `INCLUDE_BOOT_CPU: "1"`) or `--cpus` listing CPU0 selects it, and that
run belongs in its own boot (a `fresh_boot` LAVA selection). The option is the
same as in CPU_Hotplug_Latency_KPI. With only the boot CPU hot-pluggable the
default run SKIPs and names the option.

When selected, the boot CPU is cycled last in every iteration, so a boot CPU
that does not come back online does not stop the other CPUs being cycled, and
the FAIL line then says that it stays offline until reboot. Before the boot CPU is
cycled, the log names the CPUs that passed in that iteration, so a kernel
panic while bringing it online leaves that record on the console.

Each cycle checks:

- offline: `cpuN/online` reads 0, the CPU leaves the online mask, a task
  pinned with `taskset` cannot run on it, and its CPUFreq policy no longer
  lists it in `affected_cpus`;
- online: `cpuN/online` reads 1, the CPU is back in the online mask, a
  pinned task runs on it (field 39 of its `/proc/self/stat`) and its
  `regs/identification/midr_el1` is the same as before the cycle;
- the CPUFreq policy, governor and minimum are the same as before the
  cycle, the maximum is not above the earlier one (thermal limits may lower
  it) and `affected_cpus` lists the CPU again;
- the cpuidle state names and `disable` flags are unchanged and the CPU
  enters an idle state again within `--idle-wait` seconds.

After every iteration the kernel log of that iteration is scanned for
hotplug, PSCI and cpuidle failures, lockup, RCU stall and hung task
reports, and BUG, WARNING and Oops blocks whose stack is in the hotplug, idle
or CPU bring-up path (other fault reports are printed as warnings), and the
online mask must equal the one at start. From the
end of the first to the last iteration (`system_resource_snapshot`)
MemAvailable may not fall by more than 64 MiB, unreclaimable slab may not
grow by more than 16 MiB, the task count by more than 64 and the allocated
file handles by more than 256. The result
names the first failing iteration; `results/CPU_Hotplug_Stability/` keeps
`cycles.tsv`, `health.tsv`, `baseline.txt` and the per-iteration kernel logs.

CPUs without a writable `cpuN/online` (for example a CPU that hosts a
resident Trusted OS) are not cycled. Every CPU taken offline is brought back
online on exit, including on interruption. The suite needs root, SKIPs with
fewer than two online CPUs and FAILs when `CONFIG_HOTPLUG_CPU=y` but no CPU
is hot-pluggable.
