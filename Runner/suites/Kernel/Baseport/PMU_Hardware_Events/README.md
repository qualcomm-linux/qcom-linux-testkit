# PMU_Hardware_Events

Validate generic PMU hardware events through `perf stat`.

## What is checked

Every check runs on the first online CPU of each `armv8_pmuv3` PMU instance, so
heterogeneous systems with several PMUs are covered per instance.
With several PMU instances `taskset` is required to pin each measurement, otherwise
that PMU is reported as SKIP. A single PMU runs unpinned when `taskset` is missing.

- Required: `cycles` and `instructions` count above zero.
- Optional (SKIP when unsupported): `branches`, `branch-misses`,
  `bus-cycles`, `stalled-cycles-frontend`, `stalled-cycles-backend`.
- `instructions/cycles` stays below `--max-ipc`, `branch-misses` does not
  exceed `branches` and stall cycles do not exceed `cycles`.
- `{cycles,instructions}` can be scheduled as one counter group.

## Run

```sh
cd Runner/suites/Kernel/Baseport/PMU_Hardware_Events
./run.sh
./run.sh --max-ipc 16 --iterations 300000 --timeout 60
```

Defaults: `PMU_MAX_IPC=16`, `PMU_CPU_ITERS=300000`, `PMU_PERF_TIMEOUT=60`.
## Prerequisites

The image must provide `perf`, a POSIX shell and base utilities, and the SoC
must expose an `armv8_pmuv3` PMU under `/sys/bus/event_source/devices`. Without
`perf` or a PMU, or when `perf_event_paranoid` blocks a non-root user, the test
reports SKIP. No packages are installed at runtime and systemd is not needed.
Shared helpers live in `Runner/utils/lib_pmu.sh`.

## Results and logs

Evidence (perf CSV output) is kept under `results/PMU_Hardware_Events/run-*` in the working
directory. The verdict is written to `PMU_Hardware_Events.res` next to `run.sh`.
A PMU that is present but cannot count a required event is FAIL, never SKIP.
