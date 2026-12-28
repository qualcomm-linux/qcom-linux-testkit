# CPUFreq_Governor_Bus_Vote_Stability

Runs `../CPUFreq_Governor_Bus_Vote/run.sh` `--iterations` times (default 5,
each run takes seconds to a minute) and reports the first failing iteration.
Base build, debugfs and root required; the sibling suite must be present.

- Every iteration must end PASS (FAIL names the first bad one with its FAIL
  lines; the per-iteration log is kept under `results/`).
- With 4 or more iterations, the median MemAvailable of the last three runs may
  be at most `--max-mem-drop-kb` (default 65536) below the median of runs 2 to
  half (run 1 is warm-up); this is a coarse guard, not a measured goal.
  SUnreclaim is sampled per run and judged only when `--max-sunreclaim-kb` is
  given.
- A run that SKIPs after an earlier run passed FAILs; the PASS message reports
  the passed and skipped counts.
- SIGTERM is forwarded to the running child, which restores the policies.
- The process count may grow by at most 20.
- SKIP: every iteration SKIPped (no vote provider or no debugfs).

The console shows one `iter result mem_available_kb tasks` line per run.

## Standalone usage

```sh
./run.sh [--iterations 5] [--settle-ms 300] [--max-mem-drop-kb 65536] [--max-sunreclaim-kb N]
```

LAVA parameters: `ITERATIONS`, `SETTLE_MS`, `MAX_MEM_DROP_KB`, `MAX_SUNRECLAIM_KB` (same defaults).
