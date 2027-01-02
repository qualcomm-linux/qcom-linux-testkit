# PMU_Cycle_Event

Validate the PMU cycle counter with `perf stat`.

## What is checked

- `cycles` counts above zero for a busy workload pinned to each online CPU.
- The architected `<pmu>/cpu_cycles/` event counts on every PMU instance, measured on a schedulable online CPU of that PMU (SKIP for a PMU with none, or with several PMUs when `taskset` is missing).
- Cycle count grows when the workload is doubled.

## Run

```sh
cd Runner/suites/Kernel/Baseport/PMU_Cycle_Event
./run.sh
./run.sh --max-cpus 2 --iterations 500000 --timeout 90
```

Defaults: `PMU_CYCLE_MAX_CPUS=0` (all CPUs), `PMU_CPU_ITERS=300000`,
`PMU_PERF_TIMEOUT=60`. CLI options override the environment. `taskset` is
used for pinning when present, otherwise one unpinned measurement is made.
The console output of every run, including early SKIP exits, is also kept in
`PMU_Cycle_Event.log` next to `run.sh`.
## Prerequisites

The image must provide `perf`, a POSIX shell and base utilities, and the SoC
must expose an Arm PMUv3 CPU PMU (`armv8_*` or `armv9_*`) under `/sys/bus/event_source/devices`. Without
`perf`, or when `perf_event_paranoid` blocks a non-root user, the test
reports SKIP. With no PMU in sysfs the test is SKIP unless the devicetree, `CONFIG_ARM_PMU` in the kernel config or the kernel log say a CPU PMU should exist, in which case it is FAIL ("PMU described by the platform but not registered"). No packages are installed at runtime and systemd is not needed.
Shared helpers live in `Runner/utils/lib_pmu.sh` (see `Runner/utils/lib_pmu.md`).

## Results and logs

Evidence (perf CSV output) is kept under `results/PMU_Cycle_Event/run-*` in the working
directory. The verdict is written to `PMU_Cycle_Event.res` next to `run.sh`.
A PMU that is present but cannot count a required event is FAIL, never SKIP.
