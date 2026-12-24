# Sched_PELT_CFS_Behaviour_Validation

Functional validation of CFS fairness, kernel sleep accounting and load stability (PELT). Default (base) build, no overlay or debug config.

Per iteration:
1. Fairness: two nice-0 busy tasks are pinned to one CPU, released behind a pipe barrier, and `/proc/<pid>/schedstat` runtime is sampled each second over `--fairness-seconds`. PASS when min/max runtime ratio >= `--min-ratio`. The console shows per-task runtimes, the steady-state (second half) ratio and the per-second ratios, so a startup skew (total ratio low, steady ratio high) can be told from a persistent imbalance (both low).
2. Sleep tracking: a periodic task (`--run-ms` run / `--sleep-ms` sleep) runs with `kernel.sched_schedstats=1` (restored on exit). The kernel mean sleep, from `/proc/self/sched` `sum_sleep_runtime` or else the `sched:sched_stat_sleep` tracepoint, must be within `--sleep-tol-pct` of the programmed sleep and cover the periods.
3. Stable load: an unpinned 50% duty task runs `--stable-periods` periods of `--stable-period-ms`; the `se.nr_migrations` delta in the second half must be <= `--max-migrations`, and the measured duty must be 35-65% or the workload is rejected.

Only the kernel log window of the run is judged, for fault blocks attributed to the exercised scheduler symbols.

Usage: `./run.sh [--iterations N] [--fairness-seconds N] [--min-ratio R] [--cpu N|auto] [--run-ms N] [--sleep-ms N] [--sleep-tol-pct N] [--sleep-periods N] [--stable-period-ms N] [--stable-periods N] [--max-migrations N]`

LAVA parameters: `ITERATIONS`, `FAIRNESS_SECONDS`, `MIN_RATIO`, `SLEEP_TOL_PCT`, `MAX_MIGRATIONS`, `CPU`.

SKIP: python3 or `/proc/<pid>/schedstat` missing (whole suite); the sleep case when `kernel.sched_schedstats` is absent or not writable, or neither `sum_sleep_runtime` nor the tracepoint exists; an unreadable kernel log only warns; a 50% duty workload whose measured duty stays outside 35-65% after retries is a SKIP (machine loaded). Unknown options FAIL.
Evidence is under `results/Sched_PELT_CFS_Behaviour_Validation/run-*/` (`*.kv` client output per step).
