# lib_pmu.sh

Shared helpers for the Arm PMU (PMUv3) validation suites under
`Runner/suites/Kernel/Baseport/PMU_*`.

## Using the library

Consumers must source `functestlib.sh` first and then `lib_pmu.sh`, and call
`pmu_check_prereqs` before any assertion:

```sh
. "$TOOLS/functestlib.sh"
. "$TOOLS/lib_pmu.sh"
pmu_check_prereqs
case $? in
    0) ;;
    1) test_result_finish FAIL "$PMU_FAIL_REASON" ;;
    *) test_result_finish SKIP "$PMU_SKIP_REASON" ;;
esac
```

The library never installs packages and only needs `perf`, a POSIX shell and
base utilities. It is sourced, never executed.

## Helpers

| Helper | Purpose |
| --- | --- |
| `pmu_list_devices` | List Arm PMUv3 CPU PMUs in sysfs: `armv8_pmuv3*` and the CPU-specific names the `arm_pmuv3` driver registers (`armv8_cortex_a55`, `armv8_cortex_a78`, `armv9_*`, `armv8_neoverse_*`). Uncore PMUs are not listed. |
| `pmu_device_cpus` / `pmu_device_for_cpu` / `pmu_first_cpu_of_device` | Map PMU instances to the CPUs they serve (`cpus` or `cpumask`). |
| `pmu_schedulable_cpu_of_device` | Print the lowest online CPU of a PMU that `taskset` can schedule on (returns 2 when `taskset` is missing). |
| `pmu_reexec_with_transcript` | Re-run the suite with console output copied to a suite-owned transcript file and exit with its status. |
| `pmu_check_prereqs` | Return 2 and set `PMU_SKIP_REASON` when perf or access is missing, or when no CPU PMU is in sysfs and nothing says one should exist. Return 1 and set `PMU_FAIL_REASON` ("PMU described by the platform but not registered") when sysfs has no CPU PMU but `pmu_cpu_pmu_expected` finds evidence. |
| `pmu_cpu_pmu_expected` | Read-only check for evidence that the platform has a CPU PMU: an enabled devicetree node (`armv8-pmuv3` or an Arm core `-pmu` compatible, uncore nodes ignored) under `/proc/device-tree` or `/sys/firmware/devicetree/base`, `CONFIG_ARM_PMU=y` or `CONFIG_ARM_PMUV3=y` in `/proc/config.gz`, or a kernel log line with `hw perfevents`, `PMU driver` or `armv8_pmuv3`. Sets `PMU_EVIDENCE`. Unreadable sources are ignored. Test overrides: `PMU_DT_ROOT`, `PMU_CONFIG_GZ`, `PMU_DMESG_FILE`. |
| `pmu_measure` | Run one bounded, optionally CPU-pinned `perf stat` around a `cpu`, `mem` or `read` workload and set `PMU_COUNT`. |
| `pmu_event_count` | Read one event back from a `perf stat -x,` file, so members of a counter group measured in the same run can be compared. |
| `pmu_make_read_file` | Create the fixture used by the `read` workload (`PMU_READ_FILE`). |
| `pmu_replay_output` | Replay a bounded excerpt of saved perf output to the console through `log_file_with_label`, so the common `log()` rewrites LAVA signal tokens. The raw file is untouched. |
