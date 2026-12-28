# TMC_Crash_Trace_Retention_KPI

Debug build KPI of the retained TMC trace device: retained bytes and full-read throughput (KB/s median/min/max over SAMPLES reads after WARMUP). Run in the boot that follows TMC_Crash_Trace_Retention; SKIP when no /dev/crash_tmc_* exists.

Debug build only. Reads `/dev/crash_tmc_*`, which the TMC driver registers in
the boot after a panic when the retained metadata and trace CRCs are valid
(`register_crash_dev_interface`, coresight-tmc-core.c). Run it after the verify
phase of TMC_Crash_Trace_Retention in the same job.

## Standalone usage

    ./run.sh [--samples N] [--warmup N] [--min-kbps KBPS] [--dev-dir /dev]

Result `TMC_Crash_Trace_Retention_KPI.res`, evidence under `results/`. Parameters: SAMPLES WARMUP MIN_KBPS .

SKIP: no `/dev/crash_tmc_*` (the previous boot retained nothing; on every image
without a preceding crash this suite SKIPs, so it is dispatched only after the
retention suite). FAIL: unreadable or empty device, differing reads, growth of
descriptors or memory, a TMC fault block, an unmet MIN_KBPS goal.
