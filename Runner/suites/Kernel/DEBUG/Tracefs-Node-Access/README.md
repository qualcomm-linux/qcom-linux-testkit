# Tracefs-Node-Access

Debug build validation. Functional: one reader walks tracefs and reads every readable regular file.

Tracefs is `/sys/kernel/tracing`, else `/sys/kernel/debug/tracing`, else it is
mounted (and unmounted afterwards). The suite never writes to tracefs. Blocking
files are excluded: `trace_pipe`, `per_cpu/*/trace_pipe*`, `trace_pipe_raw`.
Shared logic is in `Runner/utils/lib_tracefs.sh`.

## What is asserted

- Each read finishes (no progress for `READ_TIMEOUT` seconds is a hang; progress is a new file or CPU time consumed by the read) with success or EINVAL, ENODEV, EPERM or EBUSY (logged); other errno FAILs.
- Every `options/*` file reads `0` or `1`.
- `tracing_on`, `current_tracer` and `set_event` are unchanged.
- No tracefs/ftrace-attributed kernel fault in the test window.

Tracer state checks FAIL if another component changes tracing during the run;
use an otherwise idle board.

## SKIP reasons

- tracefs not registered in `/proc/filesystems`.
- tracefs not mounted and the mount fails (reason printed).
- No readable file below the tracefs root.

## Standalone usage

    ./run.sh [--tracefs DIR] [--read-timeout SEC]

- `--tracefs DIR` (YAML `TRACEFS`, default auto)
- `--read-timeout SEC` (YAML `READ_TIMEOUT`, default 30)

Defaults equal the YAML params: `READ_TIMEOUT=30`, `TRACEFS` empty (auto). No LAVA, controller or network is needed;
the result is `Tracefs-Node-Access.res` and evidence is under `results/Tracefs-Node-Access/`.

Excluded from reads: `trace_pipe*` and every `*_raw` file (`trace_pipe_raw`, `snapshot_raw`), which use the blocking ring-buffer read path. A node that vanishes during the walk (removed instance or event) is logged and tolerated only when the path no longer exists; reads run with `LC_ALL=C`.
