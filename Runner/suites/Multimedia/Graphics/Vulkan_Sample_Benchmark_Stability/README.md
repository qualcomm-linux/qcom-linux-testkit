# Vulkan_Sample_Benchmark_Stability

Repeat the Vulkan example benchmark ITERATIONS times and require each run valid and the mean frame time CV within CV_MAX percent. Config 1/base or 2/overlay image; examples directory must be provided.

## What it checks
- Each sample in `--samples` is run from its own directory as
  `<sample> -f -b -bw WARMUP -br RUNTIME -bf result.csv -bt` (the option names of
  the Sascha Willems examples' `base/vulkanexamplebase.cpp`).
- Exit status 0, a result file with a summary line, a frame-time row per frame,
  duration not shorter than RUNTIME (and at most one frame longer), frames equal
  to fps x duration, frame times summing to the duration, mean/p50/p99 frame time.
- No `DEVICE_LOST` in the sample output and no GPU/IOMMU fault in the kernel log
  window of the run (`kernel_log_filter_faults`).

## Parameters
| Option | Env | Default |
|---|---|---|
| `--examples-dir` | `EXAMPLES_DIR` | `unset` |
| `--samples` | `SAMPLES` | `bloom` |
| `--warmup` | `WARMUP` | `2` |
| `--runtime` | `RUNTIME` | `10` |
| `--timeout` | `RUN_TIMEOUT` | `unset` |
| `--iterations` | `ITERATIONS` | `3` |
| `--cv-max` | `CV_MAX` | `15` (bound given by the test specification for this suite) |
| `--mem-drop-max-kb` | `MEM_DROP_MAX_KB` | `unset` (MemAvailable drop is reported, gated only when set) |

## Standalone usage
```
./run.sh --examples-dir /opt/vulkan-examples/bin --samples bloom
```
The same options and defaults apply under LAVA. Evidence is written to
`results/Vulkan_Sample_Benchmark_Stability/` and the verdict to `Vulkan_Sample_Benchmark_Stability.res`.

## SKIP conditions
- A named example binary is not found (searched `--examples-dir`, its `bin/`, or
  the image locations), or it exits non-zero reporting missing shaders/assets.
- `vulkaninfo` is absent, lists no device, or lists only CPU devices (llvmpipe).
- No connected DRM connector, or no Wayland compositor socket.

## FAIL conditions
Non-zero exit or timeout, missing/short/inconsistent result file, device lost,
GPU kernel fault.
CV of the per-iteration mean frame time above `CV_MAX`, a leftover sample process, or the Vulkan device no longer enumerating.

Note: the Vulkan examples are an external fixture (image-provided or sideloaded) and are never built by this suite. Concurrency is not provided: the benchmark is fullscreen on a single output.

## Resource health per iteration
Every iteration prints MemAvailable and the system process count; the GPU render
node and hardware Vulkan device must still be present, and the process count may
not grow by more than 20 over the first iteration. A SKIP reason (missing assets)
after a valid first iteration is a FAIL, not a SKIP.

## Open gaps
Only the `bloom` sample is the default; other samples, GPU load from concurrent
clients, thermal throttling and kmemleak (debug build) are not covered.
`weston_pick_env_or_start` may stop and restart Weston to get a socket; the
compositor state is not restored afterwards.
