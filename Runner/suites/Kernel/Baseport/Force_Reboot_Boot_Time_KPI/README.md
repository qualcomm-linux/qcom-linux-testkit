# Force_Reboot_Boot_Time_KPI

KPI level of the forced reboot check. Destructive, base image, lemans-evk
`fresh_boot` only. Workload: `ITERATIONS` (default 5) cycles of `reboot -f`
through the [Force_Reboot_Validation](../Force_Reboot_Validation/README.md)
runner, which also keeps all its functional checks. After every reset the
verify phase reads systemd's `FinishTimestampMonotonic` (seconds since the
kernel started, a time-to-ready value). The last verify discards the first
`WARMUP` cycles (default 1) and prints the per-cycle table, then
median/min/max in seconds, saved as `kpi-samples.txt` and `kpi-summary.txt`
under `results/Force_Reboot_Boot_Time_KPI/`.

PASS: every cycle passes the functional checks and the measurement completed.
FAIL: a functional check fails, systemd does not report boot completion within
120 s, no sample is left after the warm-up (`ITERATIONS` must exceed `WARMUP`),
or the median exceeds the optional `--max-boot-seconds` goal. No goal is set by
default, because none was derived from measurements. SKIP reasons are those of
Force_Reboot_Validation. The value excludes bootloader and firmware time that
precedes the kernel.

## Standalone usage

    ./run.sh --phase arm --iterations 5 [--max-boot-seconds S] [--warmup 1]
    ./run.sh --phase verify              # after each boot, until the table prints

Options are those of the Validation runner plus `--max-boot-seconds` and
`--warmup`; the YAML params have the same names in upper case.
