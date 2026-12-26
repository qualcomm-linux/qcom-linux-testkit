# IOMMU_DMA_Map_Benchmark_Functional_Validation

Functional validation of the kernel DMA map benchmark
(`kernel/dma/map_benchmark.c`, `CONFIG_DMA_MAP_BENCHMARK`) on an IOMMU-attached
platform device. Base image with the driver built in
(`CONFIG_DMA_MAP_BENCHMARK=y`, a bool option). The latency
KPI is in `Kernel/KPI/IOMMU_DMA_Map_Benchmark_KPI`.

The device is the first platform device in a `DMA`/`DMA-FQ` IOMMU group with no
bound driver (or `--device`, which is unbound from its driver and restored). It
is bound with `driver_override` and `bind`, and always restored on exit.

## Cases

1. sanity: granule 1, one thread, bidirectional, 32 bit mask.
2. granules 1, 2, 16, 511 (2M-4K), 512 (2M), 1024 (driver maximum).
3. directions bidirectional, to-device, from-device.
4. DMA mask 32 and `--wide-bits` (a device refusing the wide mask with EINVAL
   from `dma_set_mask()` is logged as a warning and a summary line stating the
   wide mask was not covered; 40 then 36 bits are tried as a fallback so the
   case still measures; any other error FAILs). A failed bind cycle stops the
   later groups and prints the kernel bind log.
5. scatter-gather mode with 1, 16 and 512 entries (dma_map_sg is reached only
   on kernels whose struct map_benchmark has map_mode; the log states the kernel).
6. one thread per online CPU.
7. EINVAL for threads 0 and 1025, seconds 0 and 301, granule 0 and 1025,
   direction 3, `dma_trans_ns` above 10 ms and node 9999, followed by a valid call.
8. `--cycles` unbind/bind/run cycles; the debugfs node must vanish and return.
9. a second unbound device must be refused while the first is bound (only run
   when a second candidate exists).

After each group, with `CONFIG_DMA_API_DEBUG`, `dma-api/error_count` must not
grow and `num_free_entries` must not fall by more than 64 (system-wide counter).
A kernel log scan limited to the test window FAILs on arm-smmu context faults,
DMA-API warnings or fault blocks of the benchmark/IOMMU paths. Every call prints
its result line on the console.

## Standalone usage

```sh
cd Runner/suites/Kernel/Baseport/IOMMU_DMA_Map_Benchmark_Functional_Validation
./run.sh
./run.sh --device 3d00000.example --seconds 2 --cycles 5
```

| Option | Default | LAVA param |
|---|---|---|
| `--seconds` | 1 | SECONDS_RUN |
| `--wide-bits` | 48 | WIDE_BITS |
| `--cycles` | 3 | CYCLES |
| `--device` | auto | DEVICE |

## SKIP reasons

No IOMMU group; `CONFIG_DMA_MAP_BENCHMARK` not enabled (named); debugfs not
mountable; the driver already serves another device; no unbound platform device
in a DMA-type group and no `--device`; missing `python3`.
