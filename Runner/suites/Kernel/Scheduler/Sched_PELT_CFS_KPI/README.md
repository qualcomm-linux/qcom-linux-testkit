# Sched_PELT_CFS_KPI

KPI measurement of scheduler behaviour. Default (base) build.

Workload: two nice-0 busy tasks on one CPU for `--fairness-seconds`, a 2 ms run / 14 ms sleep task and a 50% duty task. After `--warmup` discarded samples, `--samples` samples give median/min/max for: fairness ratio (min/max, total and steady half), kernel mean sleep (ms) and error (%), steady-state migrations (count), measured duty (%) and util_avg. The table is printed and written to `results/Sched_PELT_CFS_KPI/run-*/kpi.tsv` and `kpi-latest.tsv`.

Goals are optional and never invented: `--min-fairness` (compared with the worst sample), `--max-sleep-err-pct`, `--max-migrations` (compared with the worst sample). PASS when the measurement completed with verified data; FAIL when a supplied goal is missed or a metric has no valid sample.

Usage: `./run.sh [--samples N] [--warmup N] [--fairness-seconds N] [--cpu N|auto] [--min-fairness R] [--max-sleep-err-pct R] [--max-migrations N]`

SKIP: python3 or schedstat missing; the sleep KPI when kernel sleep accounting is unavailable; an unreadable kernel log only warns.
