# DMA-BUF heap concurrency validation

Per selected heap, WORKERS processes (default auto = 2 x online CPUs) are forked
after the parent opened the heap and allocated four shared buffers, so the heap
descriptor and the shared buffer descriptors are inherited across fork.

1. Each worker allocates ALLOCS buffers (default 150, `_High_Alloc.yaml` uses
   1500), maps each, checks zero fill under `DMA_BUF_IOCTL_SYNC` read, writes a
   per-worker/per-index pattern under sync write.
2. A pipe barrier holds every worker until all hold their buffers. The parent
   samples fds, MemAvailable, CmaFree and the system-wide dma-buf count at the
   peak (reported only). With a per-buffer source (see Image applicability) the
   first worker checks that every buffer it holds is listed under its own inode.
3. For ROUNDS rounds each worker writes its own page-sized slice of every shared
   buffer and reads back: its own slice must match exactly, slices of others
   must be zero or carry only the owner's tag.
4. Each worker re-verifies all private buffers, closes them and reallocates a
   few: recycled buffers must be zero (no stale data across free).
5. The parent checks the final shared contents, then that the descriptor count
   returned to baseline, every buffer of the cycle left the per-buffer source
   once released, MemAvailable is reported only (system-wide), and that no new DMA-BUF
   kernel errors appeared (messages present before the run are ignored).

On system heaps the allocation count is scaled down to `--mem-budget-pct` of
MemAvailable (the effective value is printed and kept in the report). On CMA and
carve-out heaps ENOMEM is the documented exhaustion outcome and is tolerated as
long as the workers collectively obtained buffers.

Image: every image (see Image applicability). SKIP: no `/dev/dma_heap`, no public heap, no Python 3, kernel
log unavailable (recorded as SKIP, other results kept).

## Parameters

CLI options override environment variables, which override defaults. The YAML params map one-to-one to these options.

```
  --heaps POLICY             auto or exact whitespace-separated heap names (default: auto)
  --workers                auto or 0..256, auto and 0 fork 2 x the online CPUs (default: auto, env DMABUF_WORKERS)
  --allocs                 value 1..5000 (default: 150, env DMABUF_ALLOCS)
  --size                   value 4096..16777216 (default: 65536, env DMABUF_ALLOCATION_BYTES)
  --rounds                 value 1..1000 (default: 8, env DMABUF_ROUNDS)
  --timeout                value 1..900 (default: 180, env DMABUF_TIMEOUT)
  --mem-tolerance-mib      value 0..4096 (default: 64, env DMABUF_MEM_TOLERANCE_MIB)
  --mem-budget-pct         value 1..80 (default: 40, env DMABUF_MEM_BUDGET_PCT)
  --recover-seconds        value 0..300 (default: 15, env DMABUF_RECOVER_SECONDS)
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

Own-buffer evidence: sysfs buffer stats (`/sys/kernel/dmabuf/buffers`) need
`CONFIG_DMABUF_SYSFS_STATS`, which the qcom-next kernel no longer has. The suite
then reads the `ino` column of debugfs `dma_buf/bufinfo` (`CONFIG_DEBUG_FS=y`
in defconfig, so every image), mounting debugfs when it is not mounted and
unmounting it afterwards. `[DMABUF-EVIDENCE]` and the client line
`DMABUF_CLIENT ... buffer_source=` name the source used, and `DMABUF_RECOVERY`
prints `own_buffers_checked=N source=...`. With neither source only the fd count
gates. Other processes' buffers never move the gate: only the inodes of this
run's own buffers are checked; the system-wide count (`buffers=`, `-1` without a
source) is reported only.

## Standalone usage

Copy the suite and `Runner/utils` to the target and run `./run.sh` (no LAVA, controller or network is needed; Python 3 from the image is used). Select heaps with `--heaps "system"`. Result: `DMA_BUF_Heap_Concurrency_Validation.res` plus evidence under `results/DMA_BUF_Heap_Concurrency_Validation/run-*` (per-heap log, TSV report, kernel-log snapshots). The `_High_Alloc.yaml` variant passes `--result-name DMA_BUF_Heap_Concurrency_Validation_High_Alloc`, so its `.res` file, evidence directory and LAVA result carry that name. Console output repeats the client tables and every verdict reason.
