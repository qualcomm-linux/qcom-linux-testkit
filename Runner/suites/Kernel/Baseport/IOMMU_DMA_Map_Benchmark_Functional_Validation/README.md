# IOMMU_DMA_Map_Benchmark_Functional_Validation

Functional validation of the kernel DMA map benchmark
(`kernel/dma/map_benchmark.c`, `CONFIG_DMA_MAP_BENCHMARK`) on an IOMMU-attached
platform device. Debug build (`distro=debug`) with the driver built in
(`CONFIG_DMA_MAP_BENCHMARK=y`, a bool option). The latency KPI is in
`Kernel/KPI/IOMMU_DMA_Map_Benchmark_KPI`, the EINVAL argument checks are in
`Kernel/Baseport/IOMMU_DMA_Map_Benchmark_Negative_Validation`.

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
5. scatter-gather mode with 1, 16 and 512 entries, when the driver has
   map_mode (first in v7.1). One probe call with map_mode 2 asks the driver:
   EINVAL means map_mode is present; rc 0 means the byte is ignored and
   `--mode sg` would run dma_map_single, so the group is logged as not covered.
6. one thread per online CPU.
7. `--cycles` unbind/bind/run cycles; the debugfs node must vanish and return.
8. a second unbound device must be refused while the first is bound (only run
   when a second candidate exists).

After each group, with `CONFIG_DMA_API_DEBUG`, `dma-api/error_count` must not
grow and `num_free_entries` must not fall by more than 64 (system-wide counter).
A kernel log scan limited to the test window FAILs on arm-smmu context faults,
DMA-API warnings or fault blocks of the benchmark/IOMMU paths. Every call prints
its result line on the console.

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
group and no `--device`; missing `python3`.
