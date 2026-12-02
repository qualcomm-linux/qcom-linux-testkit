# PMU_Cycle_Event

Validate the PMU cycle counter with `perf stat`.

## What is checked

- `cycles` counts above zero for a busy workload pinned to each online CPU.
- The architected `<pmu>/cpu_cycles/` event counts on every PMU instance.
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
## Prerequisites

The image must provide `perf`, a POSIX shell and base utilities, and the SoC
must expose an `armv8_pmuv3` PMU under `/sys/bus/event_source/devices`. Without
`perf` or a PMU, or when `perf_event_paranoid` blocks a non-root user, the test
reports SKIP. No packages are installed at runtime and systemd is not needed.
Shared helpers live in `Runner/utils/lib_pmu.sh`.

## Results and logs

Evidence (perf CSV output) is kept under `results/PMU_Cycle_Event/run-*` in the working
directory. The verdict is written to `PMU_Cycle_Event.res` next to `run.sh`.
A PMU that is present but cannot count a required event is FAIL, never SKIP.
