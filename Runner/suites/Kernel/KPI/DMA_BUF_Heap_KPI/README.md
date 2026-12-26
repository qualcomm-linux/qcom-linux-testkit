# DMA-BUF heap KPI

Single-client measurement per heap with `--warmup` discarded and `--samples`
kept cycles of allocate, mmap, sync START/END, CPU write and read of
`--size` bytes (default 1 MiB), close. Every sample's readback is verified.
Reports median/min/max for alloc_us, mmap_us, sync_start_us, sync_end_us,
write_mibps, read_mibps (Python copy through the mapping), close_us in the
log and report TSV. Goals are optional (`--max-alloc-us`, `--max-sync-end-us`,
`--min-write-mibps`, `--min-read-mibps`, 0 = disabled); a missed goal or invalid
sample FAILs. Build: base image.

## Parameters

CLI options override environment variables, which override defaults. The YAML params map one-to-one to these options.

```
  --heaps POLICY             auto or exact whitespace-separated heap names (default: auto)
  --size                   value 4096..16777216 (default: 1048576, env DMABUF_ALLOCATION_BYTES)
  --warmup                 value 0..100 (default: 3, env DMABUF_WARMUP)
  --samples                value 3..1000 (default: 15, env DMABUF_SAMPLES)
  --timeout                value 1..900 (default: 120, env DMABUF_TIMEOUT)
  --max-alloc-us           value 0..100000000 (default: 0, env DMABUF_MAX_ALLOC_US)
  --max-sync-end-us        value 0..100000000 (default: 0, env DMABUF_MAX_SYNC_END_US)
  --min-write-mibps        value 0..1000000 (default: 0, env DMABUF_MIN_WRITE_MIBPS)
  --min-read-mibps         value 0..1000000 (default: 0, env DMABUF_MIN_READ_MIBPS)
```

## Standalone usage

Copy the suite and `Runner/utils` to the target and run `./run.sh` (no LAVA, controller or network is needed; Python 3 from the image is used). Select heaps with `--heaps "system"`. Result: `DMA_BUF_Heap_KPI.res` plus evidence under `results/DMA_BUF_Heap_KPI/run-*` (per-heap log, TSV report, kernel-log snapshots). Console output repeats the client tables and every verdict reason.
