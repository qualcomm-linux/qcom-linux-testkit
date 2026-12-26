# Memlat_Idle_Vote_Validation

Memory-latency (memlat) scaling moves the CPU caches and memory buses with
the CPUs. The suite finds the path the SoC uses (`Runner/utils/lib_memlat.sh`):

- SCMI memlat devfreq (`scmi-qcom-memlat-devfreq`, glymur, mahua, hamoa,
  purwa, kaanapali machine data): CPUCP firmware votes DDR, LLCC and DDR QoS;
  each bus is a devfreq device on the `remote` governor whose `cur_freq` is
  the firmware vote.
- CPU OPP bandwidth votes (`qcom-cpufreq-hw`): each CPUFreq policy votes the
  `opp-peak-kBps` of its current OPP on its L3 (epss-l3/osm-l3) and DDR
  interconnect paths, read from `interconnect_summary` as `cpuN` requests.

Idle votes. With no test load, after `SETTLE_S`, every vote is sampled once a
second for `WINDOW_S` while the per-CPU busy time is read from `/proc/stat`.
On the CPU OPP path each policy gets its own window with the sampler pinned
(`taskset`) to a CPU of another policy: the sampler starts processes every
sample and schedutil gives new tasks a high initial utilisation, so inside the
judged policy it could hold that policy at fmax by itself. When every online
CPU is in one policy the sampler is not pinned and samples every 5 s with
shell builtins only. The pinned CPU and the reason are printed. Each CPU OPP
window also records the policy's cpufreq `stats/time_in_state` delta (with the
share spent at the highest frequency) and, in a private tracefs instance
filtered to the judged CPUs, `power:cpu_frequency`, `cpu_frequency_limits`,
`sched_switch` and `sched_wakeup`/`sched_wakeup_new` over the settle period
and the window. Per phase the console shows the task switch-ins, wakeups and
runtime (RT and deadline separately), the top 5 tasks by runtime and by
wakeups (class, kernel thread or userspace, waker, uclamp from
`/proc/<pid>/sched`), the last task switched in and the frequency events,
with the policy range, `rate_limit_us`, boost, the uclamp sysctls, any
cgroup with a non-default `cpu.uclamp.*` and, at the window start and end,
each CPU's run queue from `sched/debug` (`nr_running`, current pid, root
cfs `util_avg`/`util_est`/`runnable_avg`, `h_nr_runnable`/`h_nr_queued`,
RT and deadline counts) with its `cpu_capacity`. A line then states what the
governor had to act on: no task ran on the cluster, RT tasks ran, or the
tasks that ran; that line is in the verdict. At both window edges the suite
also checks every judged CPU's root cfs_rq for `h_nr_runnable` above
`h_nr_queued` while `nr_running` is 0 (a task cannot be runnable without
being queued). schedutil reads that count through `runnable_avg`
(`cpu_util_cfs_boost()`), so such a CPU looks fully loaded while idle. When it
holds at both edges, a FAIL names "scheduler h_nr_runnable leak (fixed
upstream by 029fd68a2633), idle clusters read as fully loaded" with the
per-CPU counts; the verdict stays FAIL, since the kernel under test carries
the defect.
A vote whose median idle sample sits at its top level (the bus held at its
maximum for at least half of the window) while its CPUs were at most
`MAX_BUSY_PCT`% busy is FAIL (an idle system must not hold L3/LLCC/DDR at
the maximum); min/median/max and the sample count are logged. On the CPU OPP path the top and floor votes are measured by
pinning each policy at its highest and lowest frequency afterwards (ranges
restored); on the devfreq path they are the ends of `available_frequencies`.
Busy CPUs, a vote that does not differ between the levels, or a vote at the
top while a userspace RT task ran on the cluster in the window (schedutil
requests the maximum while an RT task is runnable; the task is named), is
SKIP.

The latency-bound load is `stress-ng --randlist` (a randomly linked list
walked with `--verify`), else lmbench `lat_mem_rd`, pinned with `taskset`.

No memlat path on the SoC (no remote-governor devfreq device and no CPU node
with interconnects), or an unreadable debugfs on the CPU OPP path, is SKIP.
`CONFIG_SCMI_QCOM_MEMLAT_DEVFREQ` with an enabled SCMI `protocol@80` node but no
remote devfreq device, or CPU interconnects without a `cpuN` request, is FAIL.

## Usage

```sh
cd Runner/suites/Kernel/DCVS/Memlat_Idle_Vote_Validation
./run.sh [options]
```

| LAVA param | Default | Meaning |
| --- | --- | --- |
| `SETTLE_S` | 10 | Quiet time before sampling |
| `WINDOW_S` | 20 | Idle sampling window |
| `MAX_BUSY_PCT` | 20 | CPU busy percent above which a policy is not idle |

Evidence is kept in a unique directory under `results/Memlat_Idle_Vote_Validation` next to
`run.sh` and the LAVA result is `Memlat_Idle_Vote_Validation.res`. Root is required.

SPDX-License-Identifier: BSD-3-Clause(C) Qualcomm Technologies, Inc. and/or its subsidiaries.
