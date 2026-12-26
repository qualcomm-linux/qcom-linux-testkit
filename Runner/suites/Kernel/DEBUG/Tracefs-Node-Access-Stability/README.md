# Tracefs-Node-Access-Stability

Debug build validation. Stability: `ITERATIONS` rounds of concurrent readers after one warm-up pass.

Tracefs is `/sys/kernel/tracing`, else `/sys/kernel/debug/tracing`, else it is
mounted (and unmounted afterwards). The suite never writes to tracefs. Blocking
files are excluded: `trace_pipe`, `per_cpu/*/trace_pipe*`, `trace_pipe_raw`.
Shared logic is in `Runner/utils/lib_tracefs.sh`.

## What is asserted

- Every iteration clean (as in the concurrency suite).
- No system-wide file handle growth (`/proc/sys/fs/file-nr`, `--fd-growth`, default 64, measured after warm-up).
- No steady `SUnreclaim` growth (`system_resource_trend_growth`, limit `SLAB_GROWTH_KB`; a parameter without per-board data yet).
- Tracer state unchanged; no tracing-attributed kernel fault.

Tracer state checks FAIL if another component changes tracing during the run;
use an otherwise idle board.

## SKIP reasons

- tracefs not registered in `/proc/filesystems`.
- tracefs not mounted and the mount fails (reason printed).
- No readable file below the tracefs root.

## Standalone usage

    ./run.sh [--tracefs DIR] [--readers N] [--iterations N] [--read-timeout SEC] [--slab-growth-kb KB]

- `--tracefs DIR` (YAML `TRACEFS`, default auto)
- `--readers N` (YAML `READERS`, default min(nproc,8))
- `--iterations N` (YAML `ITERATIONS`, default 3)
- `--read-timeout SEC` (YAML `READ_TIMEOUT`, default 30)
- `--slab-growth-kb KB` (YAML `SLAB_GROWTH_KB`, default 8192)
- `--fd-growth N` (YAML `FD_GROWTH`, default 64)
- `--max-files N` (YAML `MAX_FILES`, default 1500): each round reads a stride sample of at most N files (all options/* kept) because a full 16k-file walk takes 5-13 min on CI boards; the full walk is asserted by Tracefs-Node-Access. The stride offset changes every round (`NR % stride == iteration % stride`), so successive rounds read different files; one round is a sample, the series covers about `ITERATIONS` offsets. If the warm-up is so slow that two rounds would not fit `--max-seconds`, the sample is reduced (min 50 files) and logged
- `--max-seconds SEC` (YAML `MAX_SECONDS`, default 540): wall-clock budget; no new iteration starts when elapsed plus the last round would pass it (logged), keeping the job under the LAVA shell timeout. A run cut short (fewer rounds than `ITERATIONS`) is not full coverage: it finishes SKIP with the reason `N of M iterations` unless a FAIL was recorded, and the file-handle trend is not judged with fewer than 2 rounds

Defaults equal the YAML params: `ITERATIONS=3`, `READERS` empty (auto), `READ_TIMEOUT=30`, `SLAB_GROWTH_KB=8192`, `FD_GROWTH=64`, `MAX_FILES=1500`, `MAX_SECONDS=540`. No LAVA, controller or network is needed;
the result is `Tracefs-Node-Access-Stability.res` and evidence is under `results/Tracefs-Node-Access-Stability/`.

Excluded from reads: `trace_pipe*` and every `*_raw` file (`trace_pipe_raw`, `snapshot_raw`), which use the blocking ring-buffer read path. A node that vanishes during the walk (removed instance or event) is logged and tolerated only when the path no longer exists; reads run with `LC_ALL=C`.

Limits: `SUnreclaim` is system-wide (other activity adds noise; the per-iteration series and trend are printed so the noise is visible) and the 8192 kB default is a coarse ceiling without per-board data. The file-handle check is system-wide (other activity adds noise; FAIL needs growth after every round and beyond the margin; the per-round values are printed). Readers start behind a start gate and each round FAILs if the reader intervals did not overlap.
