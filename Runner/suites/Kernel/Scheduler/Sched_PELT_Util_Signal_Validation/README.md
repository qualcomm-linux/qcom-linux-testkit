# Sched_PELT_Util_Signal_Validation

Functional validation of the PELT `se.avg.util_avg` signal and nice-weight CPU share. Default (base) build.

Cases, all on one pinned CPU:
1. util_avg of a 100%, 50% and 10% duty task must order 100% > 50% > 10%, each step by at least `--step-margin` (frequency invariance changes absolute values, so only the ordering is judged).
2. After `--idle-ms` of sleep the 100% task's util_avg read on wake-up must have decayed to at most a quarter (the PELT half-life is 32 ms).
3. A nice 0 and a nice 5 busy task share the CPU; the nice 0 task must get at least `--min-share` times the runtime (weights 1024:335, about 3.06).

Usage: `./run.sh [--cpu N|auto] [--periods N] [--period-ms N] [--share-seconds N] [--min-share R] [--step-margin R] [--idle-ms N]`

LAVA parameters: `CPU`, `PERIODS`, `SHARE_SECONDS`, `MIN_SHARE`, `STEP_MARGIN`.

SKIP: python3 or schedstat missing; cases 1-2 when `se.avg.util_avg` is not shown in `/proc/<pid>/sched`; an unreadable kernel log only warns.
Evidence is under `results/Sched_PELT_Util_Signal_Validation/run-*/`.
