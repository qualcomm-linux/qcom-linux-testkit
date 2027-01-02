# TMC_Crash_Trace_Retention_KPI

Debug build KPI of the retained TMC trace device: retained bytes and full-read throughput (KB/s median/min/max over SAMPLES reads after WARMUP).
**Destructive: panics the target with sysrq-c.**

Debug build only. Reads `/dev/crash_tmc_*`, which the TMC driver registers in
the boot after a panic when the retained metadata and trace CRCs are valid
(`register_crash_dev_interface`, coresight-tmc-core.c). The retained device only
exists in the boot that follows a crash, and every LAVA job starts with a power
cycle that loses DDR, so the suite crashes the target itself.

## Phases

1. `arm`: runs `../TMC_Crash_Trace_Retention/run.sh --phase arm` into
   `--state-dir` (TMC with `tracedata` and `metadata` regions, ETR `resrv` mode,
   routed `--source-kind` source) and publishes its verdict.
2. trigger (the YAML's last step): `../TMC_Crash_Trace_Retention/run.sh --phase
   trigger` enables the trace, turns the qcom_scm download mode off, asks for a
   warm reset and schedules the sysrq-c panic after `CRASH_DELAY` seconds.
3. `verify` (after the reboot): SKIP with the arm reason when nothing was
   armed, FAIL when the arm or trigger failed or the boot_id did not change, FAIL
   when no `/dev/crash_tmc_*` exists, then the measurement.

`--phase auto` verifies after a triggered crash in `--state-dir`, otherwise arms.

## Standalone usage

    ./run.sh --phase arm --state-dir /var/tmp/TMC_Crash_Trace_Retention_KPI [--samples N] [--warmup N] [--min-kbps KBPS]
    ../TMC_Crash_Trace_Retention/run.sh --phase trigger --state-dir /var/tmp/TMC_Crash_Trace_Retention_KPI   # panics after 20 s
    ./run.sh --phase verify --state-dir /var/tmp/TMC_Crash_Trace_Retention_KPI [--samples N] [--warmup N] [--min-kbps KBPS]   # after the reboot

Result `TMC_Crash_Trace_Retention_KPI.res`, evidence under `results/`. Parameters: PHASE SOURCE_KIND
STATE_DIR CRASH_DELAY SAMPLES WARMUP MIN_KBPS.

## LAVA

`TMC_Crash_Trace_Retention_KPI.yaml`: debug build only, `fresh_boot` on lemans-evk. It declares
`testkit: {reboot: {mode: warm, minutes: 20}}` with the `PHASE` and
`STATE_DIR` params, so the testkit LAVA controller builds the arm action
(`PHASE=arm`: arm, then the retention trigger with `--reboot-on-abort`, which
reboots a target that was not armed without a panic), a login boot without
reset, and the verify action (`PHASE=verify`). Other workflows run it with
`PHASE=auto`, a login boot action after it, then the same definition again.

SKIP: the arm phase skipped (not root, no CoreSight bus, no TMC node with
`memory-region-names` tracedata+metadata: qualcomm-linux/kernel#1779, no ETR
`resrv` mode, no routed source), with its reason. FAIL: no `/dev/crash_tmc_*` after a triggered crash and reset, unreadable or
empty device, a retained size that differs between reads, a TMC fault block, an
unmet MIN_KBPS goal, a failed arm or trigger phase, no reset after the trigger.
The PASS verdict rests on the integrity checks (non-empty, same size on every
read); with the default `MIN_KBPS=0` the read rate is printed as report-only.
