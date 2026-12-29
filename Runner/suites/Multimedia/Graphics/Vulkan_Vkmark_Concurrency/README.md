# Vulkan_Vkmark_Concurrency

Concurrent vkmark wayland clients sharing the GPU and compositor.

## What it validates

CLIENTS vkmark processes are started together under one Weston session, every PID is waited for. Each client log is judged on its own (numeric score, FPS for every scene, same selected device). Every client signals ready and waits at a start gate (go file) so all leave together; start and end are taken from /proc/uptime in centiseconds, and the common window (earliest end minus latest start) must be positive and at least `OVERLAP_PCT` percent of the shortest client run. The same is repeated while one busy loop per CPU runs. Afterwards the Wayland socket must still exist and the kernel log window must hold no GPU/display fault. The kms winsys is excluded: a kms client takes the DRM master so there is no defined overlap.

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
| `SIZE / --size` | `1920x1080` | window size |
| `SCENES / --scenes` | `vertex texture shading cube clear effect2d desktop` | scenes, each run with `:duration=N` |
| `SCENE_DURATION / --scene-duration` | `5` | seconds per scene |
| `WAIT_SECS / --wait-secs` | `10` | Weston readiness timeout |
| `CLIENTS / --clients` | `2` | overlapping clients, at least 2 |
| `OVERLAP_PCT / --overlap-pct` | `50` | min common window, percent of shortest run |

## SKIP conditions

- `vkmark` is not installed.
- No Vulkan physical device listed, or only software devices.
- No connected DRM display for the on-screen winsys.
- The requested vkmark window-system plugin cannot be loaded (that winsys only).

## Standalone usage

Copy the suite directory with `Runner/` to the target and run, no LAVA needed:

```
cd Runner/suites/Multimedia/Graphics/Vulkan_Vkmark_Concurrency
./run.sh --winsys wayland --size 1920x1080 --clients 2
cat Vulkan_Vkmark_Concurrency.res
```

Every YAML parameter is the upper-case environment variable of the same name
with the same default. Evidence is kept under `results/`.
The kms winsys stops Weston and the display manager and restores them on exit.
A bad option publishes `Vulkan_Vkmark_Concurrency FAIL` in `Vulkan_Vkmark_Concurrency.res`.
