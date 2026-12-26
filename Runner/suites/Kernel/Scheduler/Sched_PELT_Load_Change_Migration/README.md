# Sched_PELT_Load_Change_Migration

Checks that a CFS task follows its PELT utilization across CPU capacity
classes when its load rises, and that util_avg decays when it falls again.
It runs on a SoC with asymmetric CPU capacities
(`/sys/devices/system/cpu/cpuN/cpu_capacity`).

One cycle, run by `Runner/utils/sched_load_client.py phase` as a single task:

1. Wait (up to 10 s) for a 0.5 s window in which every allowed CPU is at
   most `--quiet-max` percent busy, so the run does not start on a loaded
   system.
2. Warm up light (800 us busy every 16 ms) pinned to the minimum-capacity
   CPUs, so the task starts small on a small CPU.
3. Widen the affinity to every allowed CPU and turn 100% busy for
   `--heavy-ms`, sampling its CPU, `se.avg.util_avg` and `se.avg.util_est`
   from `/proc/self/sched` every 4 ms.
4. Turn light again for `--light-ms`, sampling at every activation.

Assertions per cycle:

- **Upmigration**: the busy task reaches a CPU of higher capacity than its
  start CPU within `--up-timeout-ms`. `update_misfit_status()` flags it once
  `util_fits_cpu()` fails (fits_capacity(): utilization above 80% of the CPU
  capacity). Load balancing on a higher-capacity CPU then pulls it
  (`migrate_misfit`), using active balance through
  `active_load_balance_cpu_stop()` for the running task.
- **PELT ramp**: util_avg of the busy task (median of the last 10 samples)
  reaches 80% of the start CPU capacity.
- **PELT decay**: util_avg in the light phase falls to at most a quarter of
  the busy value (32 ms half-life).

The ramp and decay checks here follow a task that changes CPU during the
cycle, so its utilization is carried by `migrate_task_rq_fair()` and
`attach_entity_load_avg()`, and decays across wakeup migrations
(`sync_entity_load_avg()`). They also confirm the misfit condition behind
the upmigration. On every SoC, `Sched_PELT_Util_Ramp_Decay_Validation`
judges ramp, decay and util_est times against PELT-derived bounds for a
task pinned to one CPU, and `Sched_PELT_Util_Signal_Validation` judges the
duty-cycle ordering of util_avg and its decay after sleep.

Where the light task runs afterwards is reported, not judged. This is the
time to the first activation on a CPU of lower capacity than the busy
phase ended on, the share of the second half spent there, and the busiest
CPU. `find_energy_efficient_cpu()` picks the CPU with the lowest
energy-model cost, and on SoCs whose clusters share a core type that need
not be a lower-capacity CPU. EAS wakeup placement has its own suite. The
`sched_energy_aware` value and energy model presence are printed as
context.

With tracefs (root), a private instance records `sched/sched_migrate_task`
for the task's comm only, with `trace_clock` set to mono. The kernel time of
the first up move and the first light-phase move down is printed next to the
task's own measurement.

KPI: per cycle and as count/min/median/max: upmigration time, busy and
light util_avg, and the light-phase move-down time. The console shows
compacted samples (`t_ms cpu util_avg util_est`: every CPU change plus one
row per 250 ms), the CPU busy shares per phase and every threshold behind a
verdict.

No scheduler tunable is changed. CPUs are `Cpus_allowed_list` of the shell
(taskset, cpuset) intersected with the online mask, without `isolated` CPUs
(`cpu_allowed_online_list`).

## Not judged (no FAIL)

- **Start policy limited:** the CPUFreq policy of a minimum-capacity CPU
  cannot reach 80% of its schedutil reference frequency
  (`cpufreq_policy_reachable_khz` against `cpufreq_policy_ref_khz`):
  powersave, userspace at a low frequency or a low `scaling_max_freq`. The
  start policy's governor and limits are printed, and the cycle is retried.
- **Quiet window:** a cycle without one is retried, up to twice
  `--iterations` attempts.
- **No free higher-capacity CPU:** a cycle whose task stayed on its start
  class is retried when every higher-capacity CPU was more than
  `--busy-max` percent busy with other tasks.
- **util_avg unavailable:** reported, naming `/proc/<pid>/sched`. The ramp
  and decay checks then do not run.

## Results

- SKIP, only when no check failed:
  - python3 is missing;
  - no `cpu_capacity` in sysfs;
  - every allowed CPU has the same capacity and the CPUs are alike: one
    `cpuinfo_max_freq` and one core type (MIDR implementer and part), so the
    SoC is symmetric and misfit is inactive by design. The log prints, per
    CPUFreq policy, the CPUs, `cpu_capacity`, `cpuinfo_max_freq`, the
    `capacity-dmips-mhz` property of each CPU devicetree node
    (`cpuN/of_node`) and the core types. The SKIP names the two suites that
    judge PELT on such a SoC. When the CPUs differ but no CPU has a DT node
    to check, or every node has `capacity-dmips-mhz` and the capacities are
    still equal, the suite also SKIPs and gives that reason;
  - no cycle could be judged;
  - util_avg was unavailable.
- FAIL:
  - every allowed CPU has the same capacity although the CPUs differ in
    hardware (in `cpuinfo_max_freq` or core type, data independent of the
    DT capacity), and the linked CPU nodes carry no `capacity-dmips-mhz`,
    or only some do. arch_topology then keeps capacity 1024 on every CPU,
    so misfit migration cannot work. This is a DT defect, reported as FAIL
    with the missing property ("add capacity-dmips-mhz to the CPU nodes");
    on sm8750 and kaanapali it is qualcomm-linux/kernel#1794;
  - an assertion above failed in a judged cycle;
  - the workload client failed;
  - the kernel logged a fault attributed to the scheduler paths
    (`sched_kernel_fault_check`). Other faults are only reported.
- PASS: every judged cycle passed all three checks.

## Usage

Standalone on the target, as root for the trace (the same assertions as
under LAVA):

```
cd Runner/suites/Kernel/Scheduler/Sched_PELT_Load_Change_Migration
./run.sh [--iterations N] [--warm-ms MS] [--heavy-ms MS] [--light-ms MS]
         [--up-timeout-ms MS] [--quiet-max PCT] [--busy-max PCT]
```

Evidence goes to `results/Sched_PELT_Load_Change_Migration/run-*/`: the
client output per cycle, the trace and migrations, the KPI table and the
kernel log.

## Kernel source

- `kernel/sched/fair.c`: `update_misfit_status`, `util_fits_cpu`,
  `need_active_balance`, `active_load_balance_cpu_stop`,
  `find_energy_efficient_cpu`, `util_est_update`.
- `kernel/sched/pelt.c`.
- `kernel/sched/debug.c`: `/proc/<pid>/sched` fields.
- `include/trace/events/sched.h`: `sched_migrate_task`.
