# IOMMU_DMA_Map_Benchmark_Stability

Repeats `--iterations` (default 10) bind / 2-thread benchmark run / unbind
cycles on an unbound IOMMU-attached platform device with the kernel DMA map
benchmark (`CONFIG_DMA_MAP_BENCHMARK`, base image). Granules rotate 512, 1, 511.
Every iteration must return rc 0 with measured latency, keep the client's open
file descriptors constant, keep DMA-API `error_count` unchanged and
`num_free_entries` within 64 of baseline (when `CONFIG_DMA_API_DEBUG`), and the
kernel log window must hold no IOMMU or DMA-API fault. MemAvailable and
SUnreclaim are printed per iteration; SUnreclaim must not grow by more than
`--slab-growth-kb` (default 32768, a coarse leak ceiling not derived from
measurements; tune from board data) over its iteration-1 value. After the last
iteration the driver node must exist and answer one run. MemAvailable is
system-wide and only logged.

## Standalone usage

```sh
cd Runner/suites/Kernel/Stress/IOMMU_DMA_Map_Benchmark_Stability
./run.sh --iterations 20 --seconds 3 [--device NAME]
```

| Option | Default | LAVA param |
|---|---|---|
| `--iterations` | 10 | ITERATIONS |
| `--slab-growth-kb` | 32768 | SLAB_GROWTH_KB |
| `--seconds` | 2 | SECONDS_RUN |
| `--device` | auto | DEVICE |

SKIP: no IOMMU group, CONFIG_DMA_MAP_BENCHMARK not enabled, debugfs unavailable,
driver serving another device, no unbound candidate and no --device.
