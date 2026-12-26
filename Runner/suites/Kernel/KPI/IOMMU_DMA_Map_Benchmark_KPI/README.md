# IOMMU_DMA_Map_Benchmark_KPI

Measures `dma_map` / `dma_unmap` latency through the IOMMU with the kernel DMA
map benchmark (`kernel/dma/map_benchmark.c`, `CONFIG_DMA_MAP_BENCHMARK`). Base
image with the driver built in (`CONFIG_DMA_MAP_BENCHMARK=y`, a bool option).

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

## SKIP reasons

No IOMMU group; `CONFIG_DMA_MAP_BENCHMARK` not enabled (named in the message);
debugfs not mountable; the driver already serves another device; no unbound
platform device in a DMA-type group and no `--device`; missing `python3`.

Run on the base image only. Concurrency, stability and the functional ABI
rounds are separate suites and not part of this runner.
