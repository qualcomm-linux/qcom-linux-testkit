# Vulkan_Sample_Benchmark_Stability

Repeat the Vulkan example benchmark ITERATIONS times and require each run valid and the mean frame time CV within CV_MAX percent. Config 1/base or 2/overlay image; Vulkan examples tree pushed to the target or staged by CI (see Payload).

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
| Option | YAML param | Default |
|---|---|---|
| `--examples-dir` | `EXAMPLES_DIR` | `unset`: examples tree pushed to the target |
| `--app-dir` | `APP_FALLBACK_DIR` | `unset`: examples tree staged by the CI controller, used without `--examples-dir` |
| `--samples` | `SAMPLES` | `bloom` |
| `--warmup` | `WARMUP` | `2` |
| `--runtime` | `RUNTIME` | `10` |
| `--timeout` | `RUN_TIMEOUT` | `unset` |
| `--iterations` | `ITERATIONS` | `3` |
| `--cv-max` | `CV_MAX` | `15` (bound given by the test specification for this suite) |
| `--mem-drop-max-kb` | `MEM_DROP_MAX_KB` | `unset` (MemAvailable drop is reported, gated only when set) |

## Standalone usage
```
./run.sh --examples-dir /opt/vulkan-examples --samples bloom
```
The same options and defaults apply under LAVA. Evidence is written to
`results/Vulkan_Sample_Benchmark_Stability/` and the verdict to `Vulkan_Sample_Benchmark_Stability.res`.

## SKIP conditions
- The examples payload is not provided: no `--examples-dir` and no staged
  tree (`--app-dir`, `APP_FALLBACK_DIR`). No image ships the examples.
- `vulkaninfo` is absent, lists no device, or lists only CPU devices (llvmpipe).
- No connected DRM connector, or no Wayland compositor socket.

## FAIL conditions
A given or staged payload that is missing, lacks `assets/` or `shaders/`, lacks
a selected example or holds one that is not executable; an example that cannot
load its assets or shaders. Non-zero exit or timeout, missing/short/inconsistent result file, device lost,
GPU kernel fault.
CV of the per-iteration mean frame time above `CV_MAX`, a leftover sample process, or the Vulkan device no longer enumerating.

## Payload
The Vulkan examples are an external payload, never built or downloaded by this
suite. Push them to the target and pass `--examples-dir`, or let LAVA PR
validation stage the hosted `Graphics/vulkan-examples.tar.gz` (passed as
`APP_FALLBACK_DIR`). Layout of the tree, as the upstream build expects it:

```
vulkan-examples/
  bin/<example>     ARM64 example binaries (bloom by default), run from bin/
  assets/           upstream assets, resolved as ../assets/ from bin/
  shaders/          compiled upstream shaders, resolved as ../shaders/ from bin/
```

No meta-qcom image recipe or packagegroup and no Debian or Ubuntu package
ships the examples.
Concurrency is not provided: the benchmark is fullscreen on a single output.

## Resource health per iteration
Every iteration prints MemAvailable and the system process count; the GPU render
node and hardware Vulkan device must still be present, and the process count may
not grow by more than 20 over the first iteration.

## Open gaps
Only the `bloom` sample is the default; other samples, GPU load from concurrent
clients, thermal throttling and kmemleak (debug build) are not covered.
`weston_pick_env_or_start` may stop and restart Weston to get a socket; the
compositor state is not restored afterwards.
