# DMA-BUF heap stability validation

Repeats the concurrent workload of `DMA_BUF_Heap_Concurrency_Validation`
(smaller defaults: 32 buffers, 4 rounds) for `--iterations` cycles (default 10)
or `--duration` seconds (must be below `--timeout`; the client does not start
a cycle that, with `--recover-seconds`, would reach `--timeout`, and prints a
`DMABUF_NOTE` with the iterations done when it stops early). Every iteration asserts data integrity, fd count recovery and, with a per-buffer
source (see Image applicability), that the first worker's buffers are listed
while held and every buffer of the iteration is gone once released
(MemAvailable and the system-wide buffer count are logged, not gated); the first failing iteration stops the run and is
named. MemAvailable drift and SUnreclaim growth between iteration
1 and the last are system-wide counters: they are reported (a note is printed
when SUnreclaim growth exceeds `--mem-tolerance-mib`) but never gate. Per-iteration samples are
printed and stored in the report. Image: every image (see Image applicability).

## Parameters

CLI options override environment variables, which override defaults. The YAML params map one-to-one to these options.

```
  --heaps POLICY             auto or exact whitespace-separated heap names (default: auto)
  --workers                auto or 0..256, auto and 0 fork 2 x the online CPUs (default: auto, env DMABUF_WORKERS)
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

Copy the suite and `Runner/utils` to the target and run `./run.sh` (no LAVA, controller or network is needed; Python 3 from the image is used). Select heaps with `--heaps "system"`. Result: `DMA_BUF_Heap_Stability_Validation.res` plus evidence under `results/DMA_BUF_Heap_Stability_Validation/run-*` (per-heap log, TSV report, kernel-log snapshots). Console output repeats the client tables and every verdict reason.
