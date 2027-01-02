# IOMMU_DMA_Map_Benchmark_Negative_Validation

Negative ABI validation of the kernel DMA map benchmark ioctl
(`kernel/dma/map_benchmark.c`, `CONFIG_DMA_MAP_BENCHMARK`) on an IOMMU-attached
platform device. Debug build (`distro=debug`) with the driver built in
(`CONFIG_DMA_MAP_BENCHMARK=y`, a bool option). The positive paths are in
`Kernel/Baseport/IOMMU_DMA_Map_Benchmark_Functional_Validation`.

The device is the first platform device in a `DMA`/`DMA-FQ` IOMMU group with no
bound driver (or `--device`, which is unbound from its driver and restored). It
is bound with `driver_override` and `bind`, and always restored on exit.

## Cases

1. A valid call (granule 1, one thread, bidirectional, 32 bit mask) must
   succeed first, so a rejection below proves argument validation and not a
   broken node. If it fails, the test FAILs without running the rest.
2. Each out-of-range argument that `map_benchmark_ioctl()` validates must fail
   with EINVAL: threads 0 and 1025 (maximum 1024), seconds 0 and 301 (maximum
   300), granule 0 and 1025 (1 to 1024 pages), DMA direction 3 (valid 0 to 2),
   `dma_trans_ns` 10000001 (maximum 10 ms), NUMA node 9999 and map_mode 2
   (valid 0 to 1). map_mode first ships in v7.1: an older kernel ignores the
   byte and runs single mode, so there the case is judged only if the kernel
   rejects it (a backport) and is otherwise logged as not part of that kernel.
   The kernel's `pr_err` reason for each rejection is printed from the log.
3. A valid call must still succeed afterwards.

With `CONFIG_DMA_API_DEBUG`, `dma-api/error_count` must not grow and
`num_free_entries` must not fall by more than 64 (a system-wide counter). A
kernel log scan limited to the test window FAILs on arm-smmu context faults,
DMA-API warnings or fault blocks of the benchmark and IOMMU paths. Every call
prints its result line on the console.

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
cd Runner/suites/Kernel/Baseport/IOMMU_DMA_Map_Benchmark_Negative_Validation
./run.sh
./run.sh --device 3d00000.example --seconds 2
```

| Option | Default | LAVA param |
|---|---|---|
| `--seconds` | 1 | SECONDS_RUN |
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
