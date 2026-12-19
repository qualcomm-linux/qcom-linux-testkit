# PMU_Discovery

Validate that the Arm PMU is registered with the perf subsystem and described
correctly in sysfs.

## What is checked

- Number of Arm PMUv3 CPU PMU instances (`armv8_pmuv3*` or CPU-specific names such as `armv8_cortex_a55`, `armv9_cortex_a720`) and their perf `type` id.
- `format/event` and the named `events` directory.
- Architected events `cpu_cycles` (0x11) and `inst_retired` (0x08).
- Every online CPU is served by a PMU instance (`cpus`/`cpumask`). A missing CPU list is FAIL when more than one PMU is present and SKIP only for a single PMU.
- `perf list hw` lists `cycles` and `instructions`.

## Run

```sh
cd Runner/suites/Kernel/Baseport/PMU_Discovery
./run.sh
```

PASS when every applicable check passes, FAIL on any missing or wrong item.
## Prerequisites

The image must provide `perf`, a POSIX shell and base utilities, and the SoC
must expose an Arm PMUv3 CPU PMU (`armv8_*` or `armv9_*`, uncore PMUs are ignored) under `/sys/bus/event_source/devices`. Without
`perf`, or when `perf_event_paranoid` blocks a non-root user, the test
reports SKIP. With no PMU in sysfs the test is SKIP unless the devicetree, `CONFIG_ARM_PMU` in the kernel config or the kernel log say a CPU PMU should exist, in which case it is FAIL ("PMU described by the platform but not registered"). No packages are installed at runtime and systemd is not needed.
Shared helpers live in `Runner/utils/lib_pmu.sh` (see `Runner/utils/lib_pmu.md`); this suite sources it after `functestlib.sh`.

## Results and logs

Evidence (perf CSV output) is kept under `results/PMU_Discovery/run-*` in the working
directory. The verdict is written to `PMU_Discovery.res` next to `run.sh`.
The console output of every run, including early SKIP exits, is also kept in
`PMU_Discovery.log` next to `run.sh`.
A PMU that is present but cannot count a required event is FAIL, never SKIP.
