# PMU_L3D_Cache_WB

Validate the optional Arm `l3d_cache_wb` event (L3D_CACHE_WB, 0x2c) exposed
by `armv8_pmuv3`. SKIP when no PMU instance exposes it.

## What is checked

- sysfs encoding of `events/l3d_cache_wb` is `event=0x2c`.
- `<pmu>/l3d_cache_wb/` counts above zero on every exposing PMU instance
  while a write-streaming workload larger than the caches runs.
- Event sharing: `--sessions` `perf stat` sessions (default 2) count the same
  event on the same PMU. They are held at a start gate until all are running,
  then each streams memory for `--share-seconds` (default 3). All must count
  above zero and their recorded start/end times must overlap, otherwise FAIL.
- `{cycles,<pmu>/l3d_cache_wb/}` is schedulable as one counter group.

## Run

```sh
cd Runner/suites/Kernel/Baseport/PMU_L3D_Cache_WB
./run.sh
./run.sh --sessions 3 --share-seconds 4 --timeout 90
```

Defaults: `PMU_L3D_SHARE_SESSIONS=2`, `PMU_L3D_SHARE_SECONDS=3`, `PMU_MEM_BS=33554432`,
`PMU_MEM_COUNT=16`, `PMU_PERF_TIMEOUT=60`. Background perf sessions are
stopped on exit or signal.
## Prerequisites

The image must provide `perf`, a POSIX shell and base utilities, and the SoC
must expose an `armv8_pmuv3` PMU under `/sys/bus/event_source/devices`. Without
`perf` or a PMU, or when `perf_event_paranoid` blocks a non-root user, the test
reports SKIP. No packages are installed at runtime and systemd is not needed.
Shared helpers live in `Runner/utils/lib_pmu.sh`.

## Results and logs

Evidence (perf CSV output) is kept under `results/PMU_L3D_Cache_WB/run-*` in the working
directory. The verdict is written to `PMU_L3D_Cache_WB.res` next to `run.sh`.
A PMU that is present but cannot count a required event is FAIL, never SKIP.
