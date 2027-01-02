# IOMMU_DMA_Map_Benchmark_Stability

Repeats `--iterations` (default 10) bind / 2-thread benchmark run / unbind
cycles on an unbound IOMMU-attached platform device with the kernel DMA map
benchmark (`CONFIG_DMA_MAP_BENCHMARK`, debug build `distro=debug`). Granules rotate 512, 1, 511.
Every iteration must return rc 0 with measured latency, keep the client's open
file descriptors constant, keep DMA-API `error_count` unchanged and
`num_free_entries` within 64 of baseline (when `CONFIG_DMA_API_DEBUG`), and the
kernel log window must hold no IOMMU or DMA-API fault. MemAvailable and
SUnreclaim are printed per iteration; SUnreclaim must not grow by more than
`--slab-growth-kb` (default 32768, a coarse leak ceiling not derived from
measurements; tune from board data) over its iteration-1 value. After the last
iteration the driver node must exist and answer one run. MemAvailable is
system-wide and only logged.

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
cd Runner/suites/Kernel/Stress/IOMMU_DMA_Map_Benchmark_Stability
./run.sh --iterations 20 --seconds 3 [--device NAME]
```

| Option | Default | LAVA param |
|---|---|---|
| `--iterations` | 10 | ITERATIONS |
| `--slab-growth-kb` | 32768 | SLAB_GROWTH_KB |
| `--seconds` | 2 | SECONDS_RUN |
| `--device` | auto | DEVICE |

A kernel whose config shows `CONFIG_DMA_MAP_BENCHMARK` not enabled SKIPs, naming
the config source and value: that kernel does not build the driver. FAIL: the
option is `y` but the driver is not registered, or the driver is missing and no
kernel config is readable to explain it. It is also a FAIL when the driver is
registered but debugfs cannot be mounted with no debugfs policy (listed under
SKIP) restricting it, and when one client call does not return within its
`--seconds` plus 120 s.

SKIP: no IOMMU group, debugfs restricted by policy (`debugfs=off` or
`debugfs=no-mount` on the command line, or without a `debugfs=` option
`CONFIG_DEBUG_FS_ALLOW_NONE=y` or `CONFIG_DEBUG_FS_DISALLOW_MOUNT=y`), driver
serving another device, no unbound candidate and no --device.
