# Arch_Timer_Hotplug_Clockevent

Checks the CPU hotplug path of the ARM architected timer. In
`drivers/clocksource/arm_arch_timer.c` the `CPUHP_AP_ARM_ARCH_TIMER_STARTING`
state runs `arch_timer_dying_cpu()` on a CPU going offline, which disables
its timer PPI, and the tick core then detaches the CPU's clockevent.
`arch_timer_starting_cpu()` runs when the CPU comes back: it sets up the
`arch_sys_timer` clockevent again (errata check, set_next_event accessor,
registration) and enables the per-CPU PPI.

For each selected CPU, `--iterations` times:

1. the CPU is taken offline (`cpuN/online`, EBUSY retried 3 times);
2. while it is offline, `clockevents/clockevent<N>/current_device` must be
   empty: the dying CPU released its arch timer;
3. the CPU is brought back online;
4. `clockevent<N>` must be `arch_sys_timer` again;
5. its `arch_timer` count in `/proc/interrupts`, read right after the
   online, must not be below the value from before the offline, and must
   then rise above the value read after the online within 5 s of pinned
   sleeps (the PPI fires again after the online, not just before the
   offline);
6. a task pinned to it must run on it;
7. its `/proc/timer_list` tick device (device, set_next_event, event handler)
   must match the one from before the run, allowing 2 s for the switch back
   to the high resolution handler.

After the run the kernel log since the start must have no hotplug fault
(`cpu_hotplug_scan_kernel_faults`) and no `arch_timer: WARNING` (wrong PPI
trigger type). Every CPU the run took offline is brought back online on
exit, and the online mask must equal the starting one.

CPU0, the boot CPU, is cycled only when `--cpus` selects it: on some SoCs it
does not come back online (kernel#1744 on glymur).

Usage:

```
./run.sh [--cpus LIST] [--iterations N] [--timeout S]
```

Defaults: every online hot-pluggable CPU except CPU0, 3 iterations, 600 s.

SKIP: not ARM, taskset missing, one online CPU, no hot-pluggable CPU with
CONFIG_HOTPLUG_CPU unset, only CPU0 hot-pluggable, or a CPU whose offline
kept returning EBUSY. FAIL: not root, no clockevents sysfs or arch_timer
PPI, a selected CPU not on `arch_sys_timer` before the run, or any check
above. Evidence: `results/Arch_Timer_Hotplug_Clockevent/run-*/` (baseline,
per-cycle `cycles.tsv`, request logs, kernel log since the start).
