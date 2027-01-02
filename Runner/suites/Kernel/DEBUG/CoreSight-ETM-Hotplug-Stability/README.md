Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# CoreSight-ETM-Hotplug-Stability

Debug build validation (distro=debug) of CPU trace sources across CPU
hotplug. The etm4x driver registers a source (`etm<N>` or `ete<N>`) per CPU.
Hotplug removes power from the trace unit, and the driver only re-enables
boot-enabled sources on online, so a source enabled through sysfs before the
CPU went away has to be disabled and enabled again afterwards.

Objective: 20 cycles by default per traced CPU with a concurrent source, first failing cycle reported, and the descriptors held by the test shell must not grow. Raise `--cycles` (up to 1000) for a longer soak.

By default one hot-pluggable traced CPU per CPUFreq policy is cycled (one
per core type), the first non-boot CPU of the policy that can be cycled,
the next one when it has no route, no peer or refuses offline with EBUSY.
The boot CPU0 is cycled only with `--include-boot-cpu 1`, and then stands
for its policy only when no other CPU of the policy can be cycled. A
cycle takes about 8.4 s, so 20 cycles on every CPU of an 8-CPU SoC (about
23 min) do not fit a 20 min test action. `--cpus all` cycles every CPU for a full sweep.

Before the first hotplug of each selected CPU, a baseline capture runs with
the same idle hold, source, sink and capture as a cycle. It logs the route
from the source to the sink with its output and input ports, and the
source's sysfs filter (`mode`, `addr_range`, `ctxid_pid` and the exception
level filters), which the driver keeps from earlier sessions. When the
baseline has no trace for the source's trace ID, every other ETF and ETR
the source reaches is tried, ETFs first (not with `--sink`), and the cycles
use the first sink whose baseline holds the trace. Each sink whose capture
ran without the trace while another sink holds it is a FAIL naming that
sink and its route: the trace is lost on that route without any hotplug.
A CPU whose trace reaches no sink before any hotplug is not cycled: its
trace is missing without any hotplug, so its cycles could not tell a
hotplug defect.

For every selected hot-pluggable CPU with a CPU trace source, a route to
a readable sink (or `--sink`) and a baseline trace, each cycle:

1. holds every online CPU out of the cpuidle states deeper than WFI and
   logs the states held, because a power-down idle entry with a source
   enabled makes ETE time out on PM Stable Status and can make an ETM
   without save/restore lose its state; then enables the sink and the
   source and records the trace ID;
2. optionally starts a background client that enables and disables the
   source of another CPU on the same sink;
3. offlines the CPU. While it is offline, disabling the source must not hang
   and an enable must be refused, never accepted;
4. onlines the CPU, requires it in `/sys/devices/system/cpu/online`, holds
   it out of power-down idle again and logs its cpuidle states;
5. stops the concurrent client: it must have enabled at least once, must not
   have hung and must end disabled;
6. disables and re-enables the source, requires a trace ID from 1 to 111, runs
   a pinned workload, stops the source and reads the sink. The capture must
   hold frames for that trace ID with an alignment synchronization packet;
7. scans the kernel log of the cycle for CoreSight errors, CPU hotplug and
   PSCI failures, RCU stalls, lockups and blocked tasks, and oops/BUG/WARNING
   blocks in CoreSight or the hotplug path. Other drivers' oops/BUG/WARNING
   blocks are logged as warnings.

A capture after a hotplug without trace for the ID, after a baseline with
trace through the same sink, means the trace was lost by the hotplug.

A capture whose TMC buffer wrapped (the status register reported it full, or
the data starts with the four 0x7fffffff barrier words the TMC driver
inserts) holds only the newest trace and can lack the synchronization packet
the source emits at enable. It is reported as a wrapped window, not as lost
trace, and repeated once with a workload sized below the sink capacity; that
repeat must hold the synchronization packet. When a baseline needed the
repeat, the cycles of that CPU use the smaller workload.

The cpuidle states are restored after each cycle. The boot CPU0 is not
cycled by default (see below). When it is selected, it is cycled last,
after every other CPU, because its online can fail or reset the SoC
(qualcomm-linux/kernel#1744). The other CPUs' results are then logged
first. A reset still ends the run without a result file. A CPU that cannot
be brought back online ends the cycling: the CPUs not cycled yet are listed
as a SKIP subresult, because hot-plugging more CPUs with one lost reset
glymur-crd. A CPU found offline at the start, for example CPU0 lost by an
earlier run, is brought online once and left online; when that fails the
run FAILs before any CPU is hot-plugged. A CPU whose bring-up already
failed in this boot (the kernel log has `CPUn: failed to come online`,
`CPUn: failed to boot` or `psci: failed to boot CPUn`) is never written
online again, at the start, after a cycle or in the cleanup: it is
reported lost and left for a reboot. A lost CPU0 whose online returns EIO
with PSCI CPU_ON -22 is reported as qualcomm-linux/kernel#1744.

Everything enabled is disabled and every offlined CPU is restored, also on
interrupt. The suite hot-plugs CPUs: run it isolated. A per-cycle table with
offline, online, re-enable and capture times is printed and saved as
`results/CoreSight-ETM-Hotplug-Stability/run-*/cycles.tsv` with min, median and max (informational).
The engine is `Runner/utils/lib_coresight_hotplug.sh`.

The run has a time budget, `--max-seconds` (default 900 s, 0 for none). No
CPU is started whose cycles, at the longest cycle time measured so far,
would end past it, and no cycle is started that would. The CPUs and cycles
left out are reported as SKIP subresults and in the `Run summary` line. A
CPU counts toward PASS only when all its cycles ran, and a FAIL in any cycle
that ran stays FAIL, so a verdict is published within a 20 min LAVA test
action.

## Boot CPU0 and a known issue

The boot CPU0 is left out of the `all` and `policy` selections by default,
as in `CPU_Hotplug_Latency_KPI`: a boot CPU that does not come back online,
or panics doing so, takes the rest of the boot with it, so the later suites
of the same boot publish no result. Its source still serves as the
concurrent peer of the other CPUs. Cycle it with `--include-boot-cpu 1`
(`INCLUDE_BOOT_CPU`), or list it in `--cpus`; it is then cycled last.

On a board with qualcomm-linux/kernel#1744 (glymur, CPU0 does not come back
online: `CPU0: failed in unknown state` on the first attempt, PSCI -22 on a
retry, or a NULL pointer dereference in the idle tick path right after
`CPU0: Booted secondary processor`) the CPU0 online can panic or reset the
SoC, and no result file is then published. The suite prints a warning before
CPU0 is cycled; a reset at that point is the known defect, and the verdicts
of the other CPUs are already in the log.

## Known issue: a source that stays enabled

On kernels before the v7.2 CoreSight hotplug rework (qualcomm-linux/kernel#1839,
seen on qcom-6.18.y), the source still reads `enable_source` 1 while its CPU
is offline, and the disable written then leaves it enabled once the CPU is
back: no later sysfs write disables it until reboot. That CPU fails once,
naming the issue; the source is left alone from then on and the other CPUs
are still cycled. A source found enabled at the start while no sink is
enabled is such residue, not another trace session: its CPU fails and is
not cycled, the other CPUs are.

## Standalone usage

```sh
cd Runner/suites/Kernel/DEBUG/CoreSight-ETM-Hotplug-Stability
./run.sh
./run.sh --cycles 10 --cpus 2,3 --sink tmc_etf0
./run.sh --include-boot-cpu 1
./run.sh --cpus all --max-seconds 0
```

| YAML param | Option | Default |
|---|---|---|
| CYCLES | `--cycles` (1-1000) | 20 |
| CPUS | `--cpus` `all`, `policy` or a list | one per CPUFreq policy (`policy`) |
| INCLUDE_BOOT_CPU | `--include-boot-cpu` 0/1 | unset: 0, the boot CPU0 is not cycled |
| MAX_SECONDS | `--max-seconds` (0-86400, 0: none) | 900 |
| CONCURRENT | `--concurrent` 0/1 | 1 |
| SINK | `--sink` | first readable sink per source |

`CORESIGHT_ROOT`, `CORESIGHT_DEV_ROOT` and `CORESIGHT_CPU_SYS` redirect the
sysfs, device and CPU roots for host fixtures only.

## Results

- `PASS`: every cycle of every tested CPU passed. CPUs or cycles left out by
  the time budget or by EBUSY are listed as SKIP subresults.
- `FAIL`: a CPU whose trace reaches no sink before any hotplug, or a sink
  without the trace while another sink holds it, although the device tree
  enables its ETM and the route (sysfs output connections exist only between
  enabled, registered device-tree nodes, and the kernel built and enabled
  the route), a CPU found offline at the start that cannot be brought online
  or whose bring-up failed in this boot, offline or online refused (other
  than EBUSY) or the CPU is lost, an enable accepted while the CPU is
  offline, a hung source write, the source cannot be enabled again, no or
  invalid trace ID, no framed trace for the ID or no synchronization packet,
  the concurrent source never enables or is left enabled, a kernel fault, a
  CPU that could not be held out of power-down idle, or a control (cpuidle
  states included) that could not be restored, a source found enabled with
  no sink enabled at the start or one that cannot be disabled after its CPU
  came online (that CPU only, the others are still cycled).
- `SKIP`: SoC without CoreSight, no CPU trace source is hot-pluggable
  (`cpuN/online` absent or read-only), no output-connection route from the
  source to a readable sink (the device tree enables no route; a SKIP
  subresult per CPU), CPUs left after a lost CPU (subresult), offline
  refused with EBUSY on every CPU, no concurrent peer (concurrency suite), or
  a sink is already enabled (another trace session is active).

The `timeout while waiting for TMC to be Ready` message of an ETF
(qualcomm-linux/kernel#1726) is a warning, not a failure.
