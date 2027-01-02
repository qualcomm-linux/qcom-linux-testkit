# DMA-BUF heap ABI validation

Per heap, 11 independent negative and boundary cases of the DMA-HEAP and
DMA-BUF ABI:

- allocation requests that `dma_heap_buffer_alloc()` must reject: zero length,
  the largest u64 length (PAGE_ALIGN wraps it to 0), non-zero fd field, invalid
  fd_flags and invalid heap_flags (EINVAL), plus an oversize request on
  CMA/carve-out heaps (ENOMEM, EINVAL, E2BIG or EFBIG);
- page rounding: lengths 1, page-1, page, page+1 and 3 pages+1 must report the
  request rounded up to whole pages through SEEK_END;
- invalid `DMA_BUF_IOCTL_SYNC` flags (EINVAL), mmap beyond the buffer (EINVAL),
  a writable shared map of an O_RDONLY buffer (EACCES or EPERM);
- DMA_BUF_SET_NAME: the name shows in fdinfo, and an over-long (64 byte) name
  is rejected.

The oversize case runs on CMA/carve-out heaps only; it is a SKIP on system
heaps, whose allocator has no length ceiling and would hit the OOM killer. A
case whose interface is missing (fdinfo, O_RDONLY) is a SKIP, a wrong outcome a
FAIL. Data integrity is covered by `DMA_BUF_Heap_Validation`, and buffer
lifecycle and leak cycles by `DMA_BUF_Heap_Stability_Validation`. Image: every image (see Image applicability).

## Parameters

CLI options override environment variables, which override defaults. The YAML params map one-to-one to these options.

```
  --heaps POLICY             auto or exact whitespace-separated heap names (default: auto)
  --size                   value 4096..16777216 (default: 65536, env DMABUF_ALLOCATION_BYTES)
  --timeout                value 1..900 (default: 120, env DMABUF_TIMEOUT)
```

## Image applicability

From packaging (meta-qcom `recipes-kernel/linux/linux-qcom-next_git.bb`,
meta-qcom-distro `recipes-products/images`). DMA-BUF heaps are built in on
every image, and Python 3 reaches the multimedia images through
`packagegroup-qcom-test-pkgs` (python3-dbus) and `gstreamer1.0-python` in
`qcom-multimedia-image.bb`:

| Image | Kernel build | Options | Applies |
|---|---|---|---|
| base (`qcom-multimedia-image`) | `defconfig` + `hardening.config` + `prune.config` + `qcom.config` | `CONFIG_DMABUF_HEAPS=y`, `CONFIG_DMABUF_HEAPS_SYSTEM=y`, `CONFIG_DMABUF_HEAPS_CMA=y` (qcom.config) | yes |
| overlay (`qcom-multimedia-proprietary-image`, `require qcom-multimedia-image.bb`) | same kernel as base | same | yes |
| debug (`DEBUG_BUILD`) | base fragments + `kernel/configs/debug.config` + `arch/arm64/configs/qcom_debug.config` | same (debug.config still lists `CONFIG_DMABUF_SYSFS_STATS=y`, a symbol the qcom-next kernel no longer has) | yes |
| RT (`linux-qcom-next-rt_git.bb`: `require linux-qcom-next_git.bb` + `rt.config`) | base fragments + `CONFIG_PREEMPT_RT=y` | same | yes |

Release is gated on the client's own descriptor count; this suite reads
neither sysfs buffer stats nor debugfs, so it behaves the same on every image.

## Standalone usage

Copy the suite and `Runner/utils` to the target and run `./run.sh` (no LAVA, controller or network is needed; Python 3 from the image is used). Select heaps with `--heaps "system"`. Result: `DMA_BUF_Heap_ABI_Validation.res` plus evidence under `results/DMA_BUF_Heap_ABI_Validation/run-*` (per-heap log, TSV report, kernel-log snapshots). Console output repeats the client tables and every verdict reason.

Sync ioctls on a heap fd are deliberately not tested: dma_heap_ioctl() dispatches on the ioctl number only, so a sync request aliases the allocation ioctl.
