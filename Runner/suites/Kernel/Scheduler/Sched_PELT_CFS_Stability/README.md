# Sched_PELT_CFS_Stability

Stability validation of CFS behaviour. Default (base) build.

Each iteration runs a short pinned fairness pair (CPU rotates over the usable CPUs), a sleep-accounting check and a 50% duty stable-load check with the same assertions as Sched_PELT_CFS_Behaviour_Validation. The loop stops at the first failing iteration. After the loop the file handles, task count, slab and kernel memory growth are judged against a baseline (`system_resource_*`), `kernel.sched_schedstats` is restored and a fault block attributed to the exercised scheduler symbols in the run window fails the test. A per-iteration table is printed and saved as `iterations.txt`.

Usage: `./run.sh [--iterations N] [--duration SECONDS] [--fairness-seconds N] [--min-ratio R] [--sleep-tol-pct N] [--max-migrations N] [--mem-growth-kb N]`

`--duration` > 0 loops until that many seconds passed instead of counting iterations (long soak). LAVA parameters: `ITERATIONS`, `DURATION`, `FAIRNESS_SECONDS`, `MIN_RATIO`, `MAX_MIGRATIONS`, `MEM_GROWTH_KB`.

SKIP: python3 or schedstat missing; the sleep part when kernel sleep accounting is unavailable (reported on stdout, other parts still judged); an unreadable kernel log only warns; an invalid (non 35-65%) duty workload after retries is a SKIP.
Evidence is under `results/Sched_PELT_CFS_Stability/run-*/`.
