# DMA-BUF heap ABI validation

Per heap, 15 independent cases: zero length, non-zero fd field, invalid
fd_flags, invalid heap_flags, oversize request (all must fail with the documented
errno), page rounding visible through SEEK_END, size sweep with integrity, invalid
`DMA_BUF_IOCTL_SYNC` flags, mmap beyond the buffer, writable
map of an O_RDONLY buffer, dup'd-fd alias coherence, buffer outliving its fd and
heap fd, DMA_BUF_SET_NAME with fdinfo cross-check, and a 256-cycle lifecycle
leak check on fds and the sysfs buffer count. The oversize case runs on CMA/carve-out heaps only; it is a SKIP on system
heaps, whose allocator has no length ceiling and would hit the OOM killer. A case whose interface is missing
(fdinfo, O_RDONLY) is a SKIP, a wrong outcome a FAIL. Build: base image.

## Parameters

CLI options override environment variables, which override defaults. The YAML params map one-to-one to these options.

```
  --heaps POLICY             auto or exact whitespace-separated heap names (default: auto)
  --size                   value 4096..16777216 (default: 65536, env DMABUF_ALLOCATION_BYTES)
  --timeout                value 1..900 (default: 120, env DMABUF_TIMEOUT)
```

## Standalone usage

Copy the suite and `Runner/utils` to the target and run `./run.sh` (no LAVA, controller or network is needed; Python 3 from the image is used). Select heaps with `--heaps "system"`. Result: `DMA_BUF_Heap_ABI_Validation.res` plus evidence under `results/DMA_BUF_Heap_ABI_Validation/run-*` (per-heap log, TSV report, kernel-log snapshots). Console output repeats the client tables and every verdict reason.

Sync ioctls on a heap fd are deliberately not tested: dma_heap_ioctl() dispatches on the ioctl number only, so a sync request aliases the allocation ioctl.
