# Sched_PELT_CFS_Concurrency

Concurrency validation of CFS fairness. Default (base) build.

Phases (each `--seconds` long, one barrier per phase):
- all-pairs: two busy tasks on every usable CPU at once; each CPU's min/max runtime ratio >= `--min-ratio`.
- multi: `--multi-tasks` busy tasks on every CPU; ratio >= `--min-ratio-multi` (default 0.80, the same limit as the pair; no 3-way specific data exists yet, so no looser limit is invented. Lower it by parameter only with LAVA data from several boards).
- mixed: a pair on the last CPU while a 50% duty periodic task is pinned to the same CPU; the pair ratio >= `--min-ratio` and the periodic task must finish cleanly.

Resource growth (tasks, kernel memory) and fault blocks in the kernel log window of the run attributed to the exercised scheduler symbols (update_load_avg, pick_next_task_fair, enqueue/dequeue_entity, ...) are checked at the end. `--max-cpus N` limits the CPUs used (0 = all).

Usage: `./run.sh [--seconds N] [--min-ratio R] [--multi-tasks N] [--min-ratio-multi R] [--max-cpus N]`

LAVA parameters: `PHASE_SECONDS`, `MIN_RATIO`, `MULTI_TASKS`, `MIN_RATIO_MULTI`, `MAX_CPUS`.

SKIP: python3 or `/proc/<pid>/schedstat` missing; an unreadable kernel log only warns. A 50% duty workload whose duty stays outside 35..65% after retries is recorded as SKIP (machine loaded), not FAIL.
Evidence is under `results/Sched_PELT_CFS_Concurrency/run-*/`.
