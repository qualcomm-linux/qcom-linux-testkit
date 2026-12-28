# Vulkan_Vkmark_Stability

Stability of vkmark runs repeated on each window system.

## What it validates

Each iteration is a full run that must print a numeric score and a positive FPS for every scene. Between iterations the suite checks that no vkmark process remains and that the selected device is still listed; over the run it samples the compositor (weston) open fds, threads and RSS, MemAvailable, Slab and the process count after every iteration (raw samples printed), compares the last sample with the one after iteration 1 (warm-up) and FAILs on growth beyond the bounds below, and checks the kernel log window for GPU/display faults. The score coefficient of variation (population, percent) must stay at or below `CV_MAX`.

All suites select the hardware Vulkan device from `vkmark --list-devices`
(software devices such as llvmpipe/lavapipe are excluded, cross-checked with
`vulkaninfo --summary` when installed) and run it with `--use-device`. The
score and per-scene parser is `vkmark_parse_log` in `Runner/utils/lib_display.sh`.

Build requirement: image with the Qualcomm graphics stack (base or overlay);
needs `vkmark` with the wayland and, for the kms winsys, kms plugins, a Vulkan
driver for the GPU, and a connected display.

## Parameters

| Parameter / option | Default | Meaning |
|---|---|---|
| `WINSYS_LIST / --winsys` | `wayland,kms` | winsys modes to run |
| `SIZE / --size` | `1920x1080` | window size |
| `SCENES / --scenes` | `vertex texture shading cube clear effect2d desktop` | scenes, each run with `:duration=N` |
| `SCENE_DURATION / --scene-duration` | `5` | seconds per scene |
| `WAIT_SECS / --wait-secs` | `10` | Weston readiness timeout |
| `ITERATIONS / --iterations` | `3` | runs per winsys |
| `CV_MAX / --cv-max` | `10` | max score CV in percent |
| `FD_GROWTH_MAX / --fd-growth-max` | `8` | max compositor fd growth after warm-up |
| `THREAD_GROWTH_MAX / --thread-growth-max` | `8` | max compositor thread growth |
| `RSS_GROWTH_KB / --rss-growth-kb` | `51200` | max compositor RSS growth (kB) |
| `MEM_DROP_KB / --mem-drop-kb` | `204800` | max MemAvailable drop (kB) |
| `SLAB_GROWTH_KB / --slab-growth-kb` | `51200` | max Slab growth (kB) |
| `PROC_GROWTH_MAX / --proc-growth-max` | `10` | max process-count growth |

The bounds are leak guards, not performance goals; they are conservative starting values to be tuned from LAVA data. Resource trend needs `ITERATIONS >= 2`; the compositor checks apply to wayland only (kms stops Weston).

## SKIP conditions

- `vkmark` is not installed.
- No Vulkan physical device listed, or only software devices.
- No connected DRM display for the on-screen winsys.
- The requested vkmark window-system plugin cannot be loaded (that winsys only).

## Standalone usage

Copy the suite directory with `Runner/` to the target and run, no LAVA needed:

```
cd Runner/suites/Multimedia/Graphics/Vulkan_Vkmark_Stability
./run.sh --winsys wayland --size 1920x1080 --iterations 3
cat Vulkan_Vkmark_Stability.res
```

Every YAML parameter is the upper-case environment variable of the same name
with the same default. Evidence is kept under `results/`.
The kms winsys stops Weston and the display manager and restores them on exit.
A bad option publishes `Vulkan_Vkmark_Stability FAIL` in `Vulkan_Vkmark_Stability.res`.
