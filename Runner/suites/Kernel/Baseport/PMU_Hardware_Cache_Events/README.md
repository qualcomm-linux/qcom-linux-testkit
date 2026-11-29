# PMU_Hardware_Cache_Events

Validate PMU hardware cache events through `perf stat` while checksumming a
generated fixture file with `cksum` (needs `cksum` in the image).

## What is checked

Every PMU instance is exercised on a schedulable online CPU it serves. With
several PMUs `taskset` is required to pin each measurement, otherwise that PMU
is reported as SKIP. A single PMU runs unpinned when `taskset` is missing.

- Required: `L1-dcache-loads` and `L1-dcache-load-misses` count above zero.
- Optional (SKIP when unsupported): L1 icache, `LLC-*`, `dTLB-*`,
  `iTLB-*` and `branch-load*` events.
- Each access/miss pair is counted as one counter group in the same run, and
  the miss count must not exceed the access count of that run.
- A failing `cksum` on the fixture fails the measurement.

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
must expose an Arm PMUv3 CPU PMU (`armv8_*` or `armv9_*`) under `/sys/bus/event_source/devices`. Without
`perf`, or when `perf_event_paranoid` blocks a non-root user, the test
reports SKIP. With no PMU in sysfs the test is SKIP unless the devicetree, `CONFIG_ARM_PMU` in the kernel config or the kernel log say a CPU PMU should exist, in which case it is FAIL ("PMU described by the platform but not registered"). No packages are installed at runtime and systemd is not needed.
Shared helpers live in `Runner/utils/lib_pmu.sh` (see `Runner/utils/lib_pmu.md`).

## Results and logs

Evidence (perf CSV output) is kept under `results/PMU_Hardware_Cache_Events/run-*` in the working
directory. The verdict is written to `PMU_Hardware_Cache_Events.res` next to `run.sh`.
A PMU that is present but cannot count a required event is FAIL, never SKIP.
