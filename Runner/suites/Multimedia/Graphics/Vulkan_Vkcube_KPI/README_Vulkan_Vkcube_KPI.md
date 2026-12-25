# Vulkan_Vkcube_KPI

Frame-rate measurement: one discarded warm-up launch, then SAMPLES launches of FRAMES frames; fps = frames / elapsed (includes process start-up). Median, min and max are logged and written to `kpi.tsv`. The goal is optional and never invented: FAIL only when VK_MIN_FPS is supplied and the median misses it, or a launch fails. Serves PR39632 and PR55095. Base build (Turnip) and overlay build (Adreno).
The Wayland WSI under Weston is used with `--gpu_number` pinned to the hardware
device found by `vulkaninfo --summary` (INTEGRATED_GPU named Adreno or Turnip).

## Parameters (YAML and CLI)
| YAML | option | default |
|---|---|---|
| VK_SAMPLES | --samples | 5 |
| VK_MIN_FPS | --min-fps | 0 (report only) |
| VK_FRAMES | --frames | 1000 |
| VK_TIMEOUT | --timeout | 120 |
| VK_BINARIES | --binaries | vkcube vkcubepp |
| VK_PRESENT | --present | fifo |
| VK_WAIT_SECS | --wait-secs | 10 |

## Standalone usage
Copy the `Runner` tree to the target and run
`./Runner/suites/Multimedia/Graphics/Vulkan_Vkcube_KPI/run.sh [options]` without LAVA.
The verdict is in `Vulkan_Vkcube_KPI.res`, evidence in `results/Vulkan_Vkcube_KPI`. A bad option
publishes FAIL. Each launch's failure prints the tail of the client log.

## SKIP conditions
- vulkaninfo or clients absent.
- No Adreno/Turnip INTEGRATED_GPU device.
- No usable Weston runtime or a GNOME desktop session.
