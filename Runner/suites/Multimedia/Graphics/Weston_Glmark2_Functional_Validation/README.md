# Weston_Glmark2_Functional_Validation

Runs `glmark2-es2-wayland` under the running Weston with a bounded scene list
(build, texture, shading, bump, effect2d, pulsar, desktop, buffer, ideas,
jellyfish, terrain, shadow, refract, conditionals, function, loop at
`:duration=5.0`) and checks, per variant:

1. every requested scene reports a positive FPS and frame time;
2. `glmark2 Score` is numeric and above zero (and at least `MIN_SCORE` when set);
3. the `GL_VENDOR`/`GL_RENDERER`/`GL_VERSION` banner names the Qualcomm GPU
   driver, never a software renderer;
4. for `size` variants the banner `Surface Size` matches the requested size;
5. on the overlay stack the glmark2 process holds `/dev/kgsl-3d0` while running;
6. no msm/KGSL GPU fault is logged during the run.

## Variants (one YAML each, result name `Weston_Glmark2_Functional_Validation_<Suffix>`)

| YAML | glmark2 options | Suffix |
| --- | --- | --- |
| `..._Default.yaml` | none (default window) | Default |
| `..._Fullscreen.yaml` | `--fullscreen` | Fullscreen |
| `..._Size.yaml` | `--size 1920x1080` | Size |
| `..._Offscreen.yaml` | `--off-screen` | Offscreen |
| `..._Offscreen_Size.yaml` | `--off-screen --size 1920x1080` | Offscreen_Size |

## Parameters

`VARIANT`, `SIZE` (1920x1080), `DURATION` (5 s per scene), `SCENES` (auto),
`MIN_SCORE` (unset), `GRAPHICS_FLAG` (`--base`, `--overlay` or `--auto`).
Runner options: `--variant`, `--size`, `--duration`, `--scenes`, `--min-score`,
`--timeout`, `--base|--overlay|--auto`, `--wait-secs`, `--allow-relaunch`.

## Standalone usage

```sh
cd Runner/suites/Multimedia/Graphics/Weston_Glmark2_Functional_Validation
./run.sh --variant offscreen --overlay
cat Weston_Glmark2_Functional_Validation_Offscreen.res
```

No LAVA is needed. Evidence is under `results/Weston_Glmark2_Functional_Validation/`
(glmark2 log, scene table `.scenes.tsv`, kernel window `.dmesg`, `.hold`).

## SKIP conditions

- `glmark2-es2-wayland` is absent after package recovery.
- No Wayland compositor can be adopted or started (`weston_prepare_runtime` or the image runtime helper finds no socket).
- Ubuntu Server (headless), or a graphics mode that does not match the active stack (for example `--base` while the Adreno overlay is active).
- Onscreen variants (default, fullscreen, size): no connected DRM connector. Off-screen variants need none.

Everything else is a FAIL: non-zero glmark2 exit, a software renderer (llvmpipe, softpipe, ...) or a GPU that is not FD/Turnip/Adreno, a requested scene without FPS and frame time, a missing or non-positive score, an msm/KGSL GPU fault in the run window (`gpu_kernel_log_faults`), and on the overlay stack a glmark2 process that never held `/dev/kgsl-3d0`.

## Build requirement

Base (Mesa freedreno) and overlay (KGSL/Adreno) builds. The graphics stack is chosen with `display_resolve_graphics_mode`: by distribution by default, `--base`, `--overlay` or `--auto` to override.
