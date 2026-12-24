# CMA_Accounting_Read_KPI

KPI level: read cost (microseconds) of a full in-shell read of `/proc/meminfo`, which includes the CMA lines. It is not an allocator metric.
One warm-up sample, then `SAMPLES` (default 7) samples of `READS` (default 300) reads each.
Median/min/max are logged and written to `results/CMA_Accounting_Read_KPI.csv`.
`MAX_READ_US` is an optional goal for the median; unset means measure only (PASS when the
measurement completed). Resolution is 10 ms per sample divided by `READS`.

SKIP: no `CmaTotal` in `/proc/meminfo`. FAIL: invalid parameters, read failure or goal missed.

Build requirement: debug build (debug.config merged).
