# Vulkan_Sample_Benchmark_Functional_Validation

Run each selected Vulkan example (default bloom: offscreen render passes, separable blur, composition) in benchmark mode fullscreen on Wayland and validate exit status, result file, frame count against fps x duration and frame-time statistics. Config 1/base or 2/overlay image; examples directory must be provided.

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

## Standalone usage
```
./run.sh --examples-dir /opt/vulkan-examples/bin --samples bloom
```
The same options and defaults apply under LAVA. Evidence is written to
`results/Vulkan_Sample_Benchmark_Functional_Validation/` and the verdict to `Vulkan_Sample_Benchmark_Functional_Validation.res`.

## SKIP conditions
- A named example binary is not found (searched `--examples-dir`, its `bin/`, or
  the image locations), or it exits non-zero reporting missing shaders/assets.
- `vulkaninfo` is absent, lists no device, or lists only CPU devices (llvmpipe).
- No connected DRM connector, or no Wayland compositor socket.

## FAIL conditions
Non-zero exit or timeout, missing/short/inconsistent result file, device lost,
GPU kernel fault.

Note: the Vulkan examples are an external fixture (image-provided or sideloaded) and are never built by this suite. Concurrency is not provided: the benchmark is fullscreen on a single output.
