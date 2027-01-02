# IOMMU_DMA_Map_Benchmark_KPI

Measures `dma_map` / `dma_unmap` latency through the IOMMU with the kernel DMA
map benchmark (`kernel/dma/map_benchmark.c`, `CONFIG_DMA_MAP_BENCHMARK`). Debug
build (`distro=debug`) with the driver built in (`CONFIG_DMA_MAP_BENCHMARK=y`, a
bool option).

The bundled `Runner/utils/dma_map_benchmark.py` issues the `DMA_MAP_BENCHMARK`
ioctl on `/sys/kernel/debug/dma_map_benchmark`; helpers are in
`Runner/utils/lib_dma_map_benchmark.sh`.

## What it does

1. Picks the first platform device that is a member of an IOMMU group of type
   `DMA` or `DMA-FQ` and has no bound driver (or `--device`), sets
   `driver_override` to `dma_map_benchmark` and binds it. A bound device is
   never unbound unless `--device` names it; its driver is then restored.
2. One discarded warm-up run, then for each granule x thread count x direction
   `--samples` runs of `--seconds`. Reports median, min and max map and unmap
   latency and the median standard deviation in ns (the kernel resolution is
   100 ns) in a table on the console and in `results/<run>/kpi.tsv`.
3. FAIL: ioctl error, unparsable or overflowed value, zero latency (both zero,
   or either zero for 511/512-page mappings), a supplied goal missed, growth of
   `/sys/kernel/debug/dma-api/error_count` or a fall of `num_free_entries`
   by more than 64 (leak; system-wide counter, hence the slack) when
   `CONFIG_DMA_API_DEBUG` is on, an arm-smmu/IOMMU/DMA-API fault in the kernel
   log window, or a failed restore of the device.
4. Always unbinds, clears `driver_override` and rebinds the previous driver.

## Image applicability

From packaging (meta-qcom `recipes-kernel/linux/linux-qcom-next_git.bb`,
meta-qcom-distro `recipes-products/images`). The only kernel interface is
`CONFIG_DMA_MAP_BENCHMARK` (bool, depends on `DEBUG_FS`):

| Image | Kernel build | `CONFIG_DMA_MAP_BENCHMARK` | Verdict |
|---|---|---|---|
| debug (`DEBUG_BUILD`) | `defconfig` + `hardening.config` + `prune.config` + `qcom.config` + `kernel/configs/debug.config` + `arch/arm64/configs/qcom_debug.config` | not set in any fragment | SKIP until a debug fragment (`qcom_debug.config`) enables it |
| base (`qcom-multimedia-image`), overlay (`qcom-multimedia-proprietary-image`) | the same fragments without the two debug ones | not set | not a target: the benchmark is a debug facility, run on the debug build |
| RT (`linux-qcom-next-rt_git.bb`, base fragments + `rt.config`) | | not set | not a target |

## Standalone usage

```sh
cd Runner/suites/Kernel/KPI/IOMMU_DMA_Map_Benchmark_KPI
./run.sh
./run.sh --granules "1 512" --threads "1 8" --directions bidirectional \
    --seconds 5 --samples 5 --max-map-ns 20000
./run.sh --device 3d00000.example --dma-bits 48
```

| Option | Default | LAVA param |
|---|---|---|
| `--granules` | `1 511 512` (1..1024 pages) | GRANULES |
| `--threads` | `1 auto` (auto = online CPUs) | THREADS |
| `--directions` | all three | DIRECTIONS |
| `--dma-bits` | 32 | DMA_BITS |
| `--seconds` | 3 | SECONDS_RUN |
| `--samples` | 3 | SAMPLES |
| `--warmup-seconds` | 1 | WARMUP_SECONDS |
| `--map-mode` | single (or sg) | MAP_MODE |
| `--device` | auto | DEVICE |
| `--max-map-ns`, `--max-unmap-ns` | none | MAX_MAP_NS, MAX_UNMAP_NS |

Goals apply to the median of each cell and are never defaulted from a single
run. Default run time is about 18 cells x 3 samples x 3 s.

## FAIL and SKIP reasons

A kernel whose config shows `CONFIG_DMA_MAP_BENCHMARK` not enabled SKIPs, naming
the config source and value: that kernel does not build the driver. FAIL: the
option is `y` but the driver is not registered, or the driver is missing and no
kernel config is readable to explain it. It is also a FAIL when the driver is
registered but debugfs cannot be mounted with no debugfs policy (listed under
SKIP) restricting it, and when one client call does not return within its
`--seconds` plus 120 s.

SKIP: no IOMMU group; debugfs restricted by policy (`debugfs=off` or
`debugfs=no-mount` on the command line, or without a `debugfs=` option
`CONFIG_DEBUG_FS_ALLOW_NONE=y` or `CONFIG_DEBUG_FS_DISALLOW_MOUNT=y`); the
driver already serves another device; no unbound platform device in a DMA-type
group and no `--device`; missing `python3`; `--map-mode sg` when the map_mode
probe (map_mode 2 must give EINVAL) shows the driver ignores map_mode (kernels
before v7.1) and would run dma_map_single.

Run on the debug build (`distro=debug`). Concurrency, stability and the functional ABI
rounds are separate suites and not part of this runner.
