# PMU_Discovery

Validate that the Arm PMU is registered with the perf subsystem and described
correctly in sysfs.

## What is checked

- Number of `armv8_pmuv3*` instances and their perf `type` id.
- `format/event` and the named `events` directory.
- Architected events `cpu_cycles` (0x11) and `inst_retired` (0x08).
- Every online CPU is served by a PMU instance (`cpus`/`cpumask`).
- `perf list hw` lists `cycles` and `instructions`.

## Run

```sh
cd Runner/suites/Kernel/Baseport/PMU_Discovery
./run.sh
```

PASS when every applicable check passes, FAIL on any missing or wrong item.
## Prerequisites

The image must provide `perf`, a POSIX shell and base utilities, and the SoC
must expose an `armv8_pmuv3` PMU under `/sys/bus/event_source/devices`. Without
`perf` or a PMU, or when `perf_event_paranoid` blocks a non-root user, the test
reports SKIP. No packages are installed at runtime and systemd is not needed.
Shared helpers live in `Runner/utils/lib_pmu.sh`.

## Results and logs

Evidence (perf CSV output) is kept under `results/PMU_Discovery/run-*` in the working
directory. The verdict is written to `PMU_Discovery.res` next to `run.sh`.
A PMU that is present but cannot count a required event is FAIL, never SKIP.
