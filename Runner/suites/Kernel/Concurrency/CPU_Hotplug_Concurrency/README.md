# Concurrent CPU hotplug

Covers the concurrency level of PR46077 (multi-core boot). Two hot-pluggable
CPUs are taken offline and back online at the same time: CPU A from the
suite's shell and CPU B from a background worker, both started by one flag.
Meanwhile a CPU-bound task pinned with `taskset` runs on every other online
CPU. `kernel/cpu.c` serialises the two requests on `cpu_add_remove_lock`, so
both workers must complete every cycle; neither may fail with an error or
hang.

```sh
cd Runner/suites/Kernel/Concurrency/CPU_Hotplug_Concurrency
./run.sh [--iterations N] [--cpus A,B] [--load 0|1] [--timeout S]
cat CPU_Hotplug_Concurrency.res
```

By default the two CPUs come from different clusters when the board has
more than one, and CPU0 is left out when two other CPUs are hot-pluggable.
Every cycle checks `cpuN/online`, the online mask, that a pinned task cannot
run on the offline CPU and runs on it again once it is back, that the
CPU's CPUFreq policy drops it from `affected_cpus` while it is offline and
that its `midr_el1` is unchanged once it is back (`cpu_hotplug_cycle_once`). Every request is bounded to 6 s and the run to
`--timeout`; a worker still running at the deadline is reported as a hang
with its request logs.

The suite fails when either worker missed a cycle, when no cycle of the
worker finished while the shell was cycling (no overlap), when a load task
exited, moved off its CPU or got less than a quarter of its CPU time, when
the online mask differs from the start, or when the kernel log of the run has
a hotplug, PSCI or cpuidle failure, a lockup, RCU stall or hung task report,
or a BUG, WARNING or Oops whose stack is in the hotplug, idle or CPU bring-up
path (`cpu_hotplug_scan_kernel_faults`). Other fault reports, such as a
driver warning from its own worker, are printed as warnings with the lines.
Both CPUs are brought back online and all tasks are stopped on exit. Evidence
(per-worker cycle tables, load table, kernel log) is kept under
`results/CPU_Hotplug_Concurrency/`. It needs root and at least three online
CPUs, two of them hot-pluggable.
