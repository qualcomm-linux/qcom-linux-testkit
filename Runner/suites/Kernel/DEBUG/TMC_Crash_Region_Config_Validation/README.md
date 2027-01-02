# TMC_Crash_Region_Config_Validation

Debug build validation (PR40252), non-destructive. For every enabled
`arm,coresight-tmc` node that has `memory-region-names`:

- both `tracedata` and `metadata` are named (`tmc_get_reserved_region`), else FAIL;
- both phandles resolve to reserved-memory nodes with a non-zero `reg` size, the
  metadata region at least `sizeof(struct tmc_crash_metadata)` (96 bytes);
- the TMC driver registered a CoreSight device for the node (else FAIL);
- an ETR (has `buf_modes_available`) lists `resrv`, else SKIP (kernel without ETR_MODE_RESRV);
- each `/dev/crash_<sink>` present (left by an earlier crash) belongs to such a TMC
  and returns one byte for a 1 byte read.

SKIP when no TMC node declares crash regions (qualcomm-linux/kernel#1779). All
values are printed to the console; before any verdict the suite prints every
enabled `arm,coresight-tmc` node with its properties and CoreSight device
(`TMC-NODE` lines) and each ETR's `buf_modes_available` (`TMC-MODES` lines), so the
console shows how the DT and the driver were read.

## Standalone usage

    ./run.sh [--root /sys/bus/coresight/devices] [--dev-dir /dev]

Result `TMC_Crash_Region_Config_Validation.res`. Debug build (the TMC regions and
CoreSight sinks are debug-image features); other images are not dispatched.
Concurrency, stability and KPI of the retention flow are listed as open gaps in
the PR (each iteration is a reset).
