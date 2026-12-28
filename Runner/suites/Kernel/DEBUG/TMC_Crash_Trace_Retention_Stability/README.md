# TMC_Crash_Trace_Retention_Stability

Debug build validation of the retained TMC trace device under repeated open/read/close: identical content every iteration, steady kernel SUnreclaim slab and MemAvailable, clean kernel log. Run in the boot that follows TMC_Crash_Trace_Retention; SKIP when no /dev/crash_tmc_* exists.

Debug build only. Reads `/dev/crash_tmc_*`, which the TMC driver registers in
the boot after a panic when the retained metadata and trace CRCs are valid
(`register_crash_dev_interface`, coresight-tmc-core.c). Run it after the verify
phase of TMC_Crash_Trace_Retention in the same job.

## Standalone usage

    ./run.sh [--iterations N] [--mem-slack-kb KB] [--dev-dir /dev]

Result `TMC_Crash_Trace_Retention_Stability.res`, evidence under `results/`. Parameters: ITERATIONS MEM_SLACK_KB .

SKIP: no `/dev/crash_tmc_*` (the previous boot retained nothing; on every image
without a preceding crash this suite SKIPs, so it is dispatched only after the
retention suite). FAIL: unreadable or empty device, differing reads, growth of
slab or memory, a TMC fault block, an unmet MIN_KBPS goal.
