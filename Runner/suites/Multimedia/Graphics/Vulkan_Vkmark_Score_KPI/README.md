# Vulkan_Vkmark_Score_KPI

KPI measurement of the vkmark score and per-scene FPS.

## What it validates

Per winsys, `WARMUP` discarded runs then `SAMPLES` measured runs of the default scene list. The console and `results/vkmark_kpi.csv` report n, min, median, max and CV for the score (points) and for each scene (fps). The suite PASSes when every run printed a numeric score and FPS for every scene; it FAILs when a supplied `MIN_SCORE` / `MIN_SCENE_FPS` goal is missed on the median, or a run is invalid. No threshold is built in: goals are optional parameters.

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
| `WARMUP / --warmup` | `1` | discarded runs |
| `SAMPLES / --samples` | `5` | measured runs |
| `MIN_SCORE / --min-score` | `(none)` | optional median score goal |
| `MIN_SCENE_FPS / --min-scene-fps` | `(none)` | optional per-scene median FPS goal |

## SKIP conditions

- `vkmark` is not installed.
- No Vulkan physical device listed, or only software devices.
- No connected DRM display for the on-screen winsys.
- The requested vkmark window-system plugin cannot be loaded (that winsys only).

## Standalone usage

Copy the suite directory with `Runner/` to the target and run, no LAVA needed:

```
cd Runner/suites/Multimedia/Graphics/Vulkan_Vkmark_Score_KPI
./run.sh --winsys wayland --size 1920x1080 --samples 5
cat Vulkan_Vkmark_Score_KPI.res
```

Every YAML parameter is the upper-case environment variable of the same name
with the same default. Evidence is kept under `results/`.
The kms winsys stops Weston and the display manager and restores them on exit.
A bad option publishes `Vulkan_Vkmark_Score_KPI FAIL` in `Vulkan_Vkmark_Score_KPI.res`.
