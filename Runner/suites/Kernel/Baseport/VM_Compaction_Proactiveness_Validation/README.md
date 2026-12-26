# VM_Compaction_Proactiveness_Validation

Checks `/proc/sys/vm/compaction_proactiveness` against an expected value,
checks that a `kcompactd` thread exists, and observes the `compact_daemon_wake`
and `compact_migrate_scanned` deltas in `/proc/vmstat` over an idle window.
Base image.

## Standalone usage

```
./run.sh [--expected N] [--window SEC] [--max-wake-delta N] [--max-scan-delta N] [--min-idle PCT]
```

| Option | YAML param | Default |
|---|---|---|
| `--expected` | `EXPECTED` | 0 (base image value; upstream default is 20) |
| `--window` | `WINDOW` | 60 |
| `--max-wake-delta` | `MAX_WAKE_DELTA` | unset, report only |
| `--max-scan-delta` | `MAX_SCAN_DELTA` | unset, report only |
| `--min-idle` | `MIN_IDLE` | 80 |

A product that ships another value (for example 0) passes `--expected`.
Verdicts from `kcompactd()` in `mm/compaction.c`: with value 0 the thread
sleeps with `MAX_SCHEDULE_TIMEOUT`, so with `compact_daemon_wake` unchanged its
scheduler counter (`/proc/PID/schedstat` or `sched`) may grow by at most one
stale-timer expiry per thread and `compact_daemon_migrate_scanned` must not
grow. With a nonzero value and a window of 40 s or more every `kcompactd`
thread must be scheduled at least once (the proactive timeout is at most
500 ms << 6 = 32 s). When a ceiling is requested the window must reach
`--min-idle` CPU idle percent, else the suite FAILs because the ceiling
cannot be judged.
The ceilings are optional because no ceiling can be derived from the kernel:
`compact_daemon_wake` counts allocator and kswapd requests only, and
`compact_migrate_scanned` depends on fragmentation. Deltas are always printed.

## Results

* PASS: value equals expected, kcompactd present, counters monotonic, supplied
  ceilings respected, no compaction fault in the kernel log.
* FAIL: value differs, no kcompactd thread, counters missing, ceiling exceeded.
* SKIP: sysctl absent (kernel without CONFIG_COMPACTION).

Evidence is printed to the console. Run it on an otherwise idle board.
