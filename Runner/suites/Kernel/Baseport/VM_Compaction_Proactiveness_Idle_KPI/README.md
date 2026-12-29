# VM_Compaction_Proactiveness_Idle_KPI

Measures idle-board compaction activity under the current
`vm.compaction_proactiveness`: per-interval `compact_migrate_scanned` and
`compact_daemon_wake` deltas from `/proc/vmstat`, and kcompactd scheduler
switches. After a warm-up it takes several samples and reports median, min and
max in the log and in `results/VM_Compaction_Proactiveness_Idle_KPI/*/kpi.tsv`.
Base image, run on an otherwise idle board.

## Standalone usage

```
./run.sh [--samples N] [--interval SEC] [--warmup SEC] [--max-scan-median N]
```

| Option | YAML param | Default |
|---|---|---|
| `--samples` | `SAMPLES` | 5 |
| `--interval` | `INTERVAL` | 10 |
| `--warmup` | `WARMUP` | 5 |
| `--max-scan-median` | `MAX_SCAN_MEDIAN` | unset, report only |

PASS: all samples valid (counters present and monotonic) and a supplied goal
met. FAIL: invalid sample or missed goal. SKIP: sysctl absent (kernel without
CONFIG_COMPACTION). No goal is invented: none can be derived from the kernel.
