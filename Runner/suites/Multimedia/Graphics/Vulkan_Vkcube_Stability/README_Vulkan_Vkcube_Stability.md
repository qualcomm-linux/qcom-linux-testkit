# Vulkan_Vkcube_Stability

Repeated launches of vkcube and vkcubepp; every launch must exit 0 after the frame count, with no VK_ERROR_DEVICE_LOST, no leftover process, no leaked `/dev/kgsl-3d0` holder (baseline compared) and no kernel fault. MemAvailable and process count are printed for diagnosis only (system-wide memory is not a gate). Serves PR39632 and PR55095. Base build (Turnip) and overlay build (Adreno).
The Wayland WSI under Weston is used with `--gpu_number` pinned to the hardware
device found by `vulkaninfo --summary` (INTEGRATED_GPU named Adreno or Turnip).

## Parameters (YAML and CLI)
| YAML | option | default |
|---|---|---|
| VK_ITERATIONS | --iterations | 5 |
| VK_FRAMES | --frames | 300 |
| VK_TIMEOUT | --timeout | 120 |
| VK_BINARIES | --binaries | vkcube vkcubepp |
| VK_PRESENT | --present | fifo |
| VK_WAIT_SECS | --wait-secs | 10 |

## Standalone usage
Copy the `Runner` tree to the target and run
`./Runner/suites/Multimedia/Graphics/Vulkan_Vkcube_Stability/run.sh [options]` without LAVA.
The verdict is in `Vulkan_Vkcube_Stability.res`, evidence in `results/Vulkan_Vkcube_Stability`. A bad option
publishes FAIL. Each launch's failure prints the tail of the client log.

## SKIP conditions
- vulkaninfo or clients absent.
- No Adreno/Turnip INTEGRATED_GPU device.
- No usable Weston runtime or a GNOME desktop session.
