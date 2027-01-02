# CPU_Hotplug_Parallel_Race_Stress

Stress suite for CPU hotplug through the firmware (arm64 PSCI `CPU_OFF`
from `cpu_die()`/`cpu_psci_cpu_die()`, `CPU_ON` from `__cpu_up()`, the
`AFFINITY_INFO` poll in `cpu_psci_cpu_kill()`). Every hot-pluggable CPU
gets its own worker; all start on one flag and stop at one deadline. A
worker takes its CPU offline and, in the same bounded child, at once back
online, so `CPU_ON` reaches the firmware as soon as the kernel saw the CPU
off, while the other CPUs go down and up around it. `kernel/cpu.c`
serialises the requests on `cpu_add_remove_lock`; every one must complete. The sysfs writes first
serialise on `device_hotplug_lock` (`lock_device_hotplug_sysfs()` in
`drivers/base/core.c` tries the lock, sleeps 5 ms and restarts the write),
so in a hang only the writer in uninterruptible sleep is the stuck one;
the other workers' writers wait for the lock.

```sh
cd Runner/suites/Kernel/Stress/CPU_Hotplug_Parallel_Race_Stress
./run.sh [--duration S] [--write-timeout S] [--load 0|1] [--cpus LIST] [--ignore REGEX]
cat CPU_Hotplug_Parallel_Race_Stress.res
```

## Sequence

1. Seed the wall clock (`ensure_reasonable_clock`) and wait for time sync
   (`wait_for_time_sync`), so log timestamps line up with the host; every
   deadline is monotonic. Discover the online CPUs and the hot-pluggable ones (writable
   `cpuN/online`). When every online CPU is hot-pluggable the lowest one
   (normally the boot CPU) stays online, since the last online CPU cannot go
   offline. Fewer than two racing CPUs is SKIP (one CPU is
   `CPU_Hotplug_Stability`). `CONFIG_HOTPLUG_CPU=y` with no writable control
   is FAIL.
2. Write a marker to `/dev/kmsg` and stream `/dev/kmsg` for the whole run
   at a raised priority (`nice -n -10` when allowed). The race logs more than
   the ring holds; a reader that falls behind gets `EPIPE` and is restarted,
   and records are kept once by sequence number. The count of sequence
   numbers the reader missed is printed.
3. With `--load 1`, load every online CPU: `stress-ng --cpu <online>` when
   the image has it (the command is printed; at the end its worker
   processes are counted, not only the parent), else one unpinned shell
   loop per CPU, so tasks migrate
   off every CPU that goes down.
4. Race for `--duration` seconds. The pair command of every CPU is printed
   first. Each offline/online pair is bounded to twice `--write-timeout` and
   polled every 20 ms (1 s where `sleep` takes no fraction), so the poll
   does not pace the race; a pair that does not return is a hang and the
   wait state of the writer (state, wchan, kernel stack) is printed, also
   when the writer cannot be stopped. The pair child records its pid, so a
   worker that misses its margin past the deadline (printed; four pair
   bounds with 20 ms polls) still has its writer's wait state printed, and
   that writer is stopped before the online mask is checked. A failed
   pair's recovery write is bounded and logged too; a hung one is a hang. A
   rejected write or a CPU not online after its pair is a failure; the CPU is
   brought back before the next pair, and a CPU that stays offline ends its
   worker. Progress is printed every 30 s.
5. Verdicts: per CPU, the number of pairs, failures, hang and the
   min/median/max pair time in ms (table `RACE`); the load still running; every raced CPU online and
   the online mask equal to the start; the kernel log of the race (stream from
   the marker, else the ring from the marker) free of hotplug, PSCI,
   cpuidle, lockup, RCU stall and hung-task reports and of `BUG`/`WARNING`/
   `Oops` whose stack is in the hotplug or idle path
   (`cpu_hotplug_scan_kernel_faults`), and of `psci: ... fail|error` lines.
   Lines matching `--ignore` are not counted. Other fault reports are
   printed as warnings. The scan prints its source and window, every
   pattern, each line it treated as benign and each line it counted with
   the rule, and a collected/benign/counted summary
   (`cpu_hotplug_kernel_fault_report`).

Every raced CPU is registered before the race and brought back online on
exit or a signal.

## Parameters

| YAML | Option | Default |
|---|---|---|
| `RACE_DURATION` | `--duration` | 300 |
| `RACE_WRITE_TIMEOUT` | `--write-timeout` | 20 |
| `RACE_LOAD` | `--load` | 1 |
| `RACE_CPUS` | `--cpus` | every hot-pluggable CPU less one |
| `RACE_IGNORE` | `--ignore` | none |

## Related suites

`Kernel/Baseport/CPU_Hotplug_Stability` cycles one CPU at a time;
`Kernel/Baseport/CPU_Hotplug_Concurrency` races two CPUs under pinned load;
`Kernel/Baseport/CPU_Hotplug_Latency_KPI` times single requests. This
suite is the N-way race.

## Image applicability

Traced at meta-qcom 86333f14 and meta-qcom-distro 330e65e: `CONFIG_HOTPLUG_CPU`
and `CONFIG_ARM_PSCI_FW` come from the arm64 `defconfig` the linux-qcom
recipes build. `stress-ng` is in `packagegroup-qcom-utilities-profile-utils`,
which `qcom-console-image.bb` (required by `qcom-multimedia-image.bb`)
installs; without it the shell-loop load is used.

| Image | Verdict |
|---|---|
| base, overlay, debug, RT | runs |
| debian, ubuntu, centos | runs; shell-loop load when `stress-ng` is not installed |

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
