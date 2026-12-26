# DMA-BUF heap stability validation

Repeats the concurrent workload of `DMA_BUF_Heap_Concurrency_Validation`
(smaller defaults: 32 buffers, 4 rounds) for `--iterations` cycles (default 10)
or `--duration` seconds (must be below `--timeout`, leave one cycle of
headroom). Every iteration asserts data integrity, fd count, sysfs dma-buf count
recovery (MemAvailable is logged, not gated); the first failing iteration stops the run and is
named. MemAvailable drift and SUnreclaim growth between iteration
1 and the last are system-wide counters: they are reported (a note is printed
when SUnreclaim growth exceeds `--mem-tolerance-mib`) but never gate. Per-iteration samples are
printed and stored in the report. Build: base image.

## Parameters

CLI options override environment variables, which override defaults. The YAML params map one-to-one to these options.

```
  --heaps POLICY             auto or exact whitespace-separated heap names (default: auto)
  --workers                value 0..256 (default: 0, env DMABUF_WORKERS)
  --allocs                 value 1..5000 (default: 32, env DMABUF_ALLOCS)
  --size                   value 4096..16777216 (default: 65536, env DMABUF_ALLOCATION_BYTES)
  --rounds                 value 1..1000 (default: 4, env DMABUF_ROUNDS)
  --iterations             value 1..10000 (default: 10, env DMABUF_ITERATIONS)
  --duration               value 0..3000 (default: 0, env DMABUF_DURATION)
  --timeout                value 1..3000 (default: 600, env DMABUF_TIMEOUT)
  --mem-tolerance-mib      value 0..4096 (default: 64, env DMABUF_MEM_TOLERANCE_MIB)
  --mem-budget-pct         value 1..80 (default: 40, env DMABUF_MEM_BUDGET_PCT)
  --recover-seconds        value 0..300 (default: 15, env DMABUF_RECOVER_SECONDS)
```

## Standalone usage

Copy the suite and `Runner/utils` to the target and run `./run.sh` (no LAVA, controller or network is needed; Python 3 from the image is used). Select heaps with `--heaps "system"`. Result: `DMA_BUF_Heap_Stability_Validation.res` plus evidence under `results/DMA_BUF_Heap_Stability_Validation/run-*` (per-heap log, TSV report, kernel-log snapshots). Console output repeats the client tables and every verdict reason.
