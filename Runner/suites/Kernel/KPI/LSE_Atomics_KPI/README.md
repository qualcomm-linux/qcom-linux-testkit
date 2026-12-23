# LSE_Atomics_KPI

Measures the cost of an atomic increment by worker count. For LSE `LDADDAL`,
LSE `CASAL` and LL/SC `LDAXR`/`STLXR` it pins 1, 2, 4 ... and finally all
online CPUs' workers (to the first N online CPUs), releases them together on
one shared counter and times each worker. `ldadd-private` repeats `LDADDAL`
with all CPUs, each worker on its own 128-byte line, to show the
uncontended scaling. Without the `atomics` hwcap the test is skipped.

A measurement fails when a worker is not ready to start within 60 s, so a
sample is never recorded with fewer contending workers than requested.

Every sample must reach its exact total. After `--warmup` unmeasured samples,
`--samples` samples give per row:

- nanoseconds per increment per worker (mean of the workers): median, min, max;
- aggregate million increments per second (all increments over the slowest
  worker): median, min, max.

The table is printed and saved as `kpi.tsv`, with the kernel, machine,
image, python version, CPU parts per cluster and cpufreq governors in
`provenance.tsv`. The optional goals fail the test when the median
`LDADDAL` cost with one worker or with all CPUs exceeds them. Numbers depend
on the cpufreq governor and the core types; compare runs on the same board
and build.

The workers are the bundled `Runner/utils/arm64_hardening_client.py`, see
[LSE_Atomics_Concurrency_Validation](../../Concurrency/LSE_Atomics_Concurrency_Validation/README.md).

## Usage

```sh
./run.sh
./run.sh --samples 15 --kpi-iterations 1000000 --max-uncontended-ns 20
```

| Option | Default | Meaning |
|---|---|---|
| `--samples` | 7 | Measured samples per row |
| `--warmup` | 1 | Unmeasured warm-up samples |
| `--kpi-iterations` | 200000 | Increments per worker and sample |
| `--max-uncontended-ns` | none | Goal for the median LDADDAL cost with one worker |
| `--max-contended-ns` | none | Goal for the median LDADDAL cost with every CPU on one counter |

Evidence is under `./results/LSE_Atomics_KPI/run-*`, and the result in
`LSE_Atomics_KPI.res`.
