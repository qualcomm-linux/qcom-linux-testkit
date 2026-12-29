# Vulkan_Vkmark_Functional_Validation

Functional validation of vkmark (Vulkan) on the wayland and kms window systems.

## What it validates

Cases: hardware device selection, `--list-scenes` inventory, unknown winsys rejection, per winsys: explicit size run, fullscreen run, non-existent `--use-device` UUID refusal, and a GPU/display kernel fault scan of the run window (`kernel_log_window_faults`). A run passes when vkmark exits 0, prints a numeric `vkmark Score`, every requested scene prints a positive FPS and the used device UUID is the selected one.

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

## SKIP conditions

- `vkmark` is not installed.
- No Vulkan physical device listed, or only software devices.
- No connected DRM display for the on-screen winsys.
- The requested vkmark window-system plugin cannot be loaded (that winsys only).

## Standalone usage

Copy the suite directory with `Runner/` to the target and run, no LAVA needed:

```
cd Runner/suites/Multimedia/Graphics/Vulkan_Vkmark_Functional_Validation
./run.sh --winsys wayland --size 1920x1080
cat Vulkan_Vkmark_Functional_Validation.res
```

Every YAML parameter is the upper-case environment variable of the same name
with the same default. Evidence is kept under `results/`.
The kms winsys stops Weston and the display manager and restores them on exit.
A bad option publishes `Vulkan_Vkmark_Functional_Validation FAIL` in `Vulkan_Vkmark_Functional_Validation.res`.
