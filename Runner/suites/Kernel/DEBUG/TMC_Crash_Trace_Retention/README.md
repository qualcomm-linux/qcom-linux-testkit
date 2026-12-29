# TMC_Crash_Trace_Retention

Debug build validation (PR40252). **Destructive: panics the target with sysrq-c.**
Checks that a CoreSight TMC (ETF, or ETR in reserved-buffer mode) that declares
the `tracedata` and `metadata` reserved regions keeps the trace of a source
across a panic reset, and that the next boot exposes it as `/dev/crash_<sink>`.

Driver (qualcomm-linux/kernel `qcom-next`, `coresight-tmc-core.c`, `-etf.c`, `-etr.c`):
`tmc_get_reserved_region` reads the two regions, `tmc_panic_sync_etf/etr` write the
metadata and CRCs at panic, `is_tmc_crashdata_valid` checks version, trace
address and both CRCs at probe, and `register_crash_dev_interface` creates
`crash_<sink>` (misc device) only when they hold.

## Phases

1. `arm`: prints every enabled `arm,coresight-tmc` node with its properties and
   each ETR's `buf_modes_available` (`TMC-NODE`, `TMC-MODES` lines), then finds an enabled TMC with both regions (DT) whose driver device exists,
   an ETR offering `resrv` in `buf_modes_available`, and an idle source (the first
   etm/ete on a schedulable CPU, or the STM with `--source-kind stm`) routed to it
   (`coresight_active_sink_for`). Records them and its own verdict in `--state-dir`.
2. `trigger`: sets `buf_mode_preferred` to `resrv` (ETR), enables sink and source,
   keeps the source producing trace (busy loop / STM stream), records the trace ID,
   turns the qcom_scm `download_mode` off (otherwise the panic enters the
   crash-dump mode and never logs in again) and sets `/sys/kernel/reboot/mode`
   to `warm` so DDR is kept, printing both before and after,
   sets `kernel.panic=10` when it is 0 and schedules `echo c > /proc/sysrq-trigger`
   after `--crash-delay` seconds in the background. Writes no result; a failure is
   stored and reported by verify. With `--reboot-on-abort`, a target that was not
   armed, or whose trigger failed, reboots after `--crash-delay` seconds without a
   panic, so a job that waits for the login still runs verify.
3. `verify` (after the reboot): restores the recorded download and reboot modes;
   SKIP with the arm reason when nothing was armed, FAIL when the arm or trigger
   failed; then the boot_id changed, `/dev/crash_<sink>` exists, a
   "CRC mismatch in tmc crash" kernel line is a FAIL, the content is non-empty,
   not all zero, identical on two reads and consistent for a 16 byte read, and
   it holds data of the armed trace ID (ETM: with a synchronization packet in the
   oldest and newest `--window` bytes; STM: data bytes), and no TMC fault block
   in the new boot log.

`--phase auto` verifies after a trigger, otherwise arms. Because the driver only
registers the device when the metadata CRC and trace address match, the device
presence is the metadata check; the raw metadata is not exposed to user space.

## Standalone usage

    ./run.sh --phase arm --state-dir /var/tmp/tmccrash --source-kind etm
    ./run.sh --phase trigger --state-dir /var/tmp/tmccrash   # panics after 20 s
    ./run.sh --phase verify --state-dir /var/tmp/tmccrash    # after the reboot
    # or after every boot: ./run.sh --phase auto

Result `TMC_Crash_Trace_Retention.res`, evidence under `results/` (verify) and
`<state-dir>/trigger-evidence` (trigger). Parameters: `PHASE`, `SOURCE_KIND`
(etm, stm), `STATE_DIR`, `CRASH_DELAY` (20), `WINDOW` (262144), `SINK`.

## LAVA

`TMC_Crash_Trace_Retention_ETM.yaml` and `..._STM.yaml`: debug build only,
`fresh_boot` on lemans-evk. Both declare `testkit: {reboot: {mode: warm,
minutes: 20}}` with the `PHASE` and `STATE_DIR` params, so the testkit LAVA
controller builds the arm action (`PHASE=arm`: arm, then trigger with
`--reboot-on-abort`), a login boot without reset, and the verify action
(`PHASE=verify`, the trigger step does nothing). Other workflows run the
definition with `PHASE=auto`, add a login boot action after it and run the
same definition again (verify).

## Image matrix

| Image | Driver / DT | Expectation |
| --- | --- | --- |
| debug (base + debug.config) | coresight-tmc built by the kernel recipe (CONFIG_CORESIGHT_LINK_AND_SINK_TMC), regions only if the DT carries them | run |
| base / overlay without debug | not a validation target | not dispatched |

SKIP: not root, no CoreSight bus described, no TMC node with `memory-region-names`
tracedata+metadata (qualcomm-linux/kernel#1779, name printed), ETR without the
`resrv` mode, no source routed to such a TMC, a trace component already enabled.
FAIL: a node with regions but no registered device, no reset after the trigger,
missing/empty/zero/unstable `/dev/crash_<sink>`, no data of the armed trace ID,
CRC mismatch, TMC fault block.
