# DMA-BUF heap concurrency validation

Per selected heap, WORKERS processes (default 0 = 2 x online CPUs) are forked
after the parent opened the heap and allocated four shared buffers, so the heap
descriptor and the shared buffer descriptors are inherited across fork.

1. Each worker allocates ALLOCS buffers (default 150, `_High_Alloc.yaml` uses
   1500), maps each, checks zero fill under `DMA_BUF_IOCTL_SYNC` read, writes a
   per-worker/per-index pattern under sync write.
2. A pipe barrier holds every worker until all hold their buffers. The parent
   samples fds, MemAvailable and the sysfs dma-buf count at the peak and checks
   the sysfs count covers every live buffer.
3. For ROUNDS rounds each worker writes its own page-sized slice of every shared
   buffer and reads back: its own slice must match exactly, slices of others
   must be zero or carry only the owner's tag.
4. Each worker re-verifies all private buffers, closes them and reallocates a
   few: recycled buffers must be zero (no stale data across free).
5. The parent checks the final shared contents, then that the descriptor count
   returned to baseline, the sysfs dma-buf count returned within a slack of 4,
   MemAvailable is reported only (system-wide), and that no new DMA-BUF
   kernel errors appeared (messages present before the run are ignored).

On system heaps the allocation count is scaled down to `--mem-budget-pct` of
MemAvailable (the effective value is printed and kept in the report). On CMA and
carve-out heaps ENOMEM is the documented exhaustion outcome and is tolerated as
long as the workers collectively obtained buffers.

Build: base image. SKIP: no `/dev/dma_heap`, no public heap, no Python 3, kernel
log unavailable (recorded as SKIP, other results kept).

## Parameters

CLI options override environment variables, which override defaults. The YAML params map one-to-one to these options.

```
  --heaps POLICY             auto or exact whitespace-separated heap names (default: auto)
  --workers                value 0..256 (default: 0, env DMABUF_WORKERS)
  --allocs                 value 1..5000 (default: 150, env DMABUF_ALLOCS)
  --size                   value 4096..16777216 (default: 65536, env DMABUF_ALLOCATION_BYTES)
  --rounds                 value 1..1000 (default: 8, env DMABUF_ROUNDS)
  --timeout                value 1..900 (default: 180, env DMABUF_TIMEOUT)
  --mem-tolerance-mib      value 0..4096 (default: 64, env DMABUF_MEM_TOLERANCE_MIB)
  --mem-budget-pct         value 1..80 (default: 40, env DMABUF_MEM_BUDGET_PCT)
  --recover-seconds        value 0..300 (default: 15, env DMABUF_RECOVER_SECONDS)
```

## Standalone usage

Copy the suite and `Runner/utils` to the target and run `./run.sh` (no LAVA, controller or network is needed; Python 3 from the image is used). Select heaps with `--heaps "system"`. Result: `DMA_BUF_Heap_Concurrency_Validation.res` plus evidence under `results/DMA_BUF_Heap_Concurrency_Validation/run-*` (per-heap log, TSV report, kernel-log snapshots). Console output repeats the client tables and every verdict reason.
