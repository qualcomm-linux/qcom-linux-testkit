# Tracefs-Node-Access-Concurrency

Debug build validation. Concurrency: `READERS` processes (default `min(nproc, 8)`) start together and each reads the whole file list.

Tracefs is `/sys/kernel/tracing`, else `/sys/kernel/debug/tracing`, else it is
mounted (and unmounted afterwards). The suite never writes to tracefs. Blocking
files are excluded: `trace_pipe`, `per_cpu/*/trace_pipe*`, `trace_pipe_raw`.
Shared logic is in `Runner/utils/lib_tracefs.sh`.

## What is asserted

- Every reader completes all files, no hang, only the tolerated errno set, options 0/1.
- Tracer state unchanged; no tracing-attributed kernel fault.

Tracer state checks FAIL if another component changes tracing during the run;
use an otherwise idle board.

## SKIP reasons

- tracefs not registered in `/proc/filesystems`.
- tracefs not mounted and the mount fails (reason printed).
- No readable file below the tracefs root.

## Standalone usage

    ./run.sh [--tracefs DIR] [--readers N] [--iterations N] [--read-timeout SEC]

- `--tracefs DIR` (YAML `TRACEFS`, default auto)
- `--readers N` (YAML `READERS`, default min(nproc,8))
- `--iterations N` (YAML `ITERATIONS`, default 1)
- `--read-timeout SEC` (YAML `READ_TIMEOUT`, default 30)

Defaults equal the YAML params: `READERS` empty (auto), `ITERATIONS=1`, `READ_TIMEOUT=30`. No LAVA, controller or network is needed;
the result is `Tracefs-Node-Access-Concurrency.res` and evidence is under `results/Tracefs-Node-Access-Concurrency/`.

Excluded from reads: `trace_pipe*` and every `*_raw` file (`trace_pipe_raw`, `snapshot_raw`), which use the blocking ring-buffer read path. A node that vanishes during the walk (removed instance or event) is logged and tolerated only when the path no longer exists; reads run with `LC_ALL=C`.

Overlap proof: readers park at a start gate and are released together; each records start and end uptime (1/100 s). A round with more than one reader FAILs when the latest start is after the earliest end. The interval table is printed. Tracer state is re-read once after a difference; a value that returned to the baseline is treated as an external transient, a persistent change FAILs naming the keys. Nothing else may drive tracing during the run.

- `--max-seconds SEC` (YAML `MAX_SECONDS`, default 540): no further round starts when elapsed plus the last round would pass it; the suite then finishes SKIP naming elapsed time, round time, file count and readers (unless a FAIL was recorded). The first round always runs in full because this suite owns the full-walk assertion; each round logs its duration so board walk times are visible in the LAVA log.
