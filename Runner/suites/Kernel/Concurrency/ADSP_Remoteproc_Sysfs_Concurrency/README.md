# ADSP_Remoteproc_Sysfs_Concurrency

Level: concurrency. Starts WORKERS overlapping workers (capped at 2 x nproc) on the first ADSP
remoteproc sysfs: readers verify name/firmware constancy and valid state/recovery/coredump,
even-numbered writers cycle `coredump` through disabled/enabled/inline (every write must succeed,
readback must be a valid mode). nproc busy loops run in the background by default. Every worker
PID is waited on. The original coredump value is restored; the DSP is never stopped or crashed.

```sh
./run.sh [--require 0|1] [--workers N] [--iterations N] [--load 0|1]
```

SKIP: no ADSP in sysfs and DT (FAIL with `--require 1`); writer part skipped on read-only or crashed
instances; kernel log unavailable. Per-worker summaries and errors are printed and kept in `results/`.
