# Lock_Torture_KPI

Metric: total writer lock acquisitions (`Writes: Total`) divided by wall
seconds, writes/s, with 2 x online CPUs writers. Per type one warm-up run is
discarded, then `--samples` runs; median, min and max are logged and written
to `results/Lock_Torture_KPI/run-*/kpi.tsv`. A sample without `End of test:
SUCCESS`, with zero writes or an attributed fault is invalid and FAILs.
`--min-rate` (default 0, report only) is a goal for the median. No threshold is
built in because no per-board data exists yet. The rate includes the effect of
the stutter and shuffle features of locktorture and is a regression indicator
for one board and kernel, not a cross-board comparison.

SKIP: as Lock_Torture_Validation. Build: default image.

## Parameters

| Option | YAML param | Default |
|---|---|---|
| `--samples` | `SAMPLES` | `3` |
| `--sample-seconds` | `SAMPLE_SECONDS` | `10` |
| `--warmup-seconds` | `WARMUP_SECONDS` | `5` |
| `--stat-interval` | `STAT_INTERVAL` | `5` |
| `--types` | `TYPES` | `spin_lock mutex_lock` |
| `--writers` | `WRITERS` | `auto` |
| `--min-rate` | `MIN_RATE` | `0` |

## Standalone usage

Copy the repository to the target and run as root:
`cd Runner/suites/Kernel/KPI/Lock_Torture_KPI && ./run.sh [options]`. No LAVA, network or
controller is needed; the verdict is written to `Lock_Torture_KPI.res` and the same lines
are printed to stdout. The options map one to one to the YAML params above.
Evidence is under `results/Lock_Torture_KPI/run-*/`.
