# PMU_Hardware_Cache_Events

Validate PMU hardware cache events through `perf stat` while checksumming a
generated fixture file with `cksum` (needs `cksum` in the image).

## What is checked

- Required: `L1-dcache-loads` and `L1-dcache-load-misses` count above zero.
- Optional (SKIP when unsupported): L1 icache, `LLC-*`, `dTLB-*`,
  `iTLB-*` and `branch-load*` events.
- Each miss event does not exceed its matching access event.

## Run

```sh
cd Runner/suites/Kernel/Baseport/PMU_Hardware_Cache_Events
./run.sh
./run.sh --fixture-mb 64 --timeout 90
```

Default: `PMU_CACHE_FIXTURE_MB=32`. The fixture is created in the evidence
directory and removed on exit.
## Prerequisites

The image must provide `perf`, a POSIX shell and base utilities, and the SoC
must expose an `armv8_pmuv3` PMU under `/sys/bus/event_source/devices`. Without
`perf` or a PMU, or when `perf_event_paranoid` blocks a non-root user, the test
reports SKIP. No packages are installed at runtime and systemd is not needed.
Shared helpers live in `Runner/utils/lib_pmu.sh`.

## Results and logs

Evidence (perf CSV output) is kept under `results/PMU_Hardware_Cache_Events/run-*` in the working
directory. The verdict is written to `PMU_Hardware_Cache_Events.res` next to `run.sh`.
A PMU that is present but cannot count a required event is FAIL, never SKIP.
