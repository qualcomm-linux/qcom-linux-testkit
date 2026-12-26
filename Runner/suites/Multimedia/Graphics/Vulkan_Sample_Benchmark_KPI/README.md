# Vulkan_Sample_Benchmark_KPI

Measure mean fps and p99 frame time of the Vulkan example benchmark over REPEATS runs (median, min, max in a table). Optional goals MIN_FPS and MAX_P99_MS. Config 1/base or 2/overlay image; examples directory must be provided.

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
| `--repeats` | `REPEATS` | `5` |
| `--min-fps` | `MIN_FPS` | `unset` |
| `--max-p99-ms` | `MAX_P99_MS` | `unset` |

## Standalone usage
```
./run.sh --examples-dir /opt/vulkan-examples/bin --samples bloom
```
The same options and defaults apply under LAVA. Evidence is written to
`results/Vulkan_Sample_Benchmark_KPI/` and the verdict to `Vulkan_Sample_Benchmark_KPI.res`.

## SKIP conditions
- A named example binary is not found (searched `--examples-dir`, its `bin/`, or
  the image locations), or it exits non-zero reporting missing shaders/assets.
- `vulkaninfo` is absent, lists no device, or lists only CPU devices (llvmpipe).
- No connected DRM connector, or no Wayland compositor socket.

## FAIL conditions
Non-zero exit or timeout, missing/short/inconsistent result file, device lost,
GPU kernel fault.
A supplied goal (`MIN_FPS`, `MAX_P99_MS`) missed by the median; goals have no default.

Note: the Vulkan examples are an external fixture (image-provided or sideloaded) and are never built by this suite. Concurrency is not provided: the benchmark is fullscreen on a single output.

## KPI scope
Measures fps (frames / measured duration) and p99 frame time (nearest rank over
per-frame times) of the `bloom` workload, fullscreen Wayland, on the image's
hardware Vulkan device, over REPEATS runs; median/min/max are reported in
`results/Vulkan_Sample_Benchmark_KPI/kpi.tsv` and on the console. Goals are
optional. An invalid run (or lost assets after run 1) is a FAIL and discards the
measurement.

## Open gaps
Other samples, measurements under concurrent GPU load, thermal behaviour and
other display modes are not covered. `weston_pick_env_or_start` may stop and
restart Weston to obtain a socket; the compositor state is not restored.
