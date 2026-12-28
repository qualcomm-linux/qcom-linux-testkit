# Weston_Glmark2_Score_KPI

Measures `glmark2-es2-wayland` under Weston. Workload: the 16 default scenes at
5 s each, off-screen so the numbers are not limited by display refresh. After
`WARMUP` discarded runs, `SAMPLES` runs are collected. For the score (points)
and for each scene's FPS and frame time (ms) the median, min and max are
written to `results/Weston_Glmark2_Score_KPI/kpi.tsv` (columns metric, unit,
samples, median, min, max, workload) and printed to the console.

PASS when every run was valid (hardware renderer, all scenes with FPS, numeric
score, no GPU fault). Goals are optional and have no default: `MIN_SCORE`
applies to the median score, `MIN_SCENE_FPS` to the median FPS of every scene.

## Parameters

`SAMPLES` (3), `WARMUP` (1), `DURATION` (5), `SCENES` (auto), `VARIANT`
(offscreen), `MIN_SCORE`, `MIN_SCENE_FPS`, `GRAPHICS_FLAG`.

## Standalone usage

```sh
cd Runner/suites/Multimedia/Graphics/Weston_Glmark2_Score_KPI
./run.sh --samples 3 --warmup 1
cat results/Weston_Glmark2_Score_KPI/kpi.tsv
```

## SKIP conditions

- `glmark2-es2-wayland` is absent after package recovery.
- No Wayland compositor can be adopted or started (`weston_prepare_runtime` or the image runtime helper finds no socket).
- Ubuntu Server (headless), or a graphics mode that does not match the active stack (for example `--base` while the Adreno overlay is active).
- Onscreen variants chosen with `--variant`: no connected DRM connector.

Everything else is a FAIL: non-zero glmark2 exit, a software renderer (llvmpipe, softpipe, ...) or a GPU that is not FD/Turnip/Adreno, a requested scene without FPS and frame time, a missing or non-positive score, an msm/KGSL GPU fault in the run window (`gpu_kernel_log_faults`), and on the overlay stack a glmark2 process that never held `/dev/kgsl-3d0`.

## Build requirement

Base (Mesa freedreno) and overlay (KGSL/Adreno) builds. The graphics stack is chosen with `display_resolve_graphics_mode`: by distribution by default, `--base`, `--overlay` or `--auto` to override.
