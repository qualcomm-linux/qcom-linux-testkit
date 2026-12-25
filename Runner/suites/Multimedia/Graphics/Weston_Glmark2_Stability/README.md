# Weston_Glmark2_Stability

Repeats full glmark2 runs and judges every iteration with the functional
rules (all scenes with FPS, numeric score, hardware renderer, GPU hold on
overlay, no GPU fault). After each iteration it also checks that no glmark2
process is left, the runner holds no more descriptors than at the start, and
Weston still accepts a Wayland client. MemAvailable and the score of each
iteration are printed in a table. Across iterations the score coefficient of
variation (sample standard deviation over the mean) must not exceed `MAX_CV`
percent (10 by default, from the operator specification).

## Parameters

`ITERATIONS` (3, minimum 2), `DURATION` (5 s per scene), `SCENES` (auto),
`MAX_CV` (10), `VARIANT` (default), `GRAPHICS_FLAG`. Options: `--iterations`,
`--duration`, `--scenes`, `--max-cv`, `--variant`, `--size`, `--timeout`,
`--base|--overlay|--auto`, `--wait-secs`, `--allow-relaunch`.
The default takes about `ITERATIONS * (16 * DURATION + start-up)` seconds.

## Standalone usage

```sh
cd Runner/suites/Multimedia/Graphics/Weston_Glmark2_Stability
./run.sh --iterations 3 --variant offscreen
cat Weston_Glmark2_Stability.res
```

## SKIP conditions

- `glmark2-es2-wayland` is absent after package recovery.
- No Wayland compositor can be adopted or started (`weston_prepare_runtime` or the image runtime helper finds no socket).
- Ubuntu Server (headless), or a graphics mode that does not match the active stack (for example `--base` while the Adreno overlay is active).
- Onscreen variants: no connected DRM connector.

Everything else is a FAIL: non-zero glmark2 exit, a software renderer (llvmpipe, softpipe, ...) or a GPU that is not FD/Turnip/Adreno, a requested scene without FPS and frame time, a missing or non-positive score, an msm/KGSL GPU fault in the run window (`gpu_kernel_log_faults`), and on the overlay stack a glmark2 process that never held `/dev/kgsl-3d0`.

## Build requirement

Base (Mesa freedreno) and overlay (KGSL/Adreno) builds. The graphics stack is chosen with `display_resolve_graphics_mode`: by distribution by default, `--base`, `--overlay` or `--auto` to override.
