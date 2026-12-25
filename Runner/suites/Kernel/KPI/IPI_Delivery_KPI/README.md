# IPI_Delivery_KPI

Measures the cross-CPU wakeup round trip. A pinned waker and a pinned
sleeper pass one byte through two pipes, so each round trip contains two
cross-CPU wakeups. Every ordered CPU pair is measured `--rounds` times per
pass; `--warmup` passes are discarded and `--samples` passes are kept. The
suite prints a per-pair table (min, median, p99, max in microseconds per
pass), the median over samples per pair, and the KPI line with the best and
worst pair median and the worst p99. Table: `results/IPI_Delivery_KPI/run-*/ipi_kpi.csv`.

No goal is applied unless `--max-median-us` or `--max-p99-us` is given
(YAML `MAX_MEDIAN_US`, `MAX_P99_US`). PASS when every pass measured every
pair and no supplied goal was missed; FAIL for an incomplete (invalid)
measurement or a missed goal. SKIP: python3 missing, no IPI rows, fewer than
two eligible CPUs.

## Standalone usage

```
./run.sh [--samples N] [--warmup N] [--rounds N] [--cpus LIST] [--timeout S] [--max-median-us U] [--max-p99-us U] [--include-isolated]
```

Defaults: 5 samples, 1 warm-up, 1000 rounds, 300 s per pass, all online
CPUs without isolated ones. Run on an otherwise idle default build.
