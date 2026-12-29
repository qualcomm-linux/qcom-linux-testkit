# Weston_Glmark2_Concurrency

Real use: a compositor client presents frames while another GL client renders.
The runner starts `weston-simple-egl` (benchmark mode `-b` when supported) on
the Weston output, three seconds later starts `glmark2-es2-wayland --off-screen`
with a short scene list, and checks:

- glmark2 finishes with every scene reporting FPS, a numeric score and a
  hardware renderer (and holds `/dev/kgsl-3d0` on overlay);
- `weston-simple-egl` runs to its deadline (it is continuous, an earlier exit
  is a FAIL) and reports positive FPS lines while glmark2 runs;
- the glmark2 run overlaps the client run for at least `MIN_OVERLAP` percent
  (monotonic timestamps are printed);
- no msm/KGSL GPU fault is logged in the window.

The score is printed but not compared with a solo run: sharing the GPU lowers
it by design and no limit is derived without data.

## Parameters

`DURATION` (5), `SCENES` (build,texture,shading,bump,effect2d,pulsar),
`MIN_OVERLAP` (90), `GRAPHICS_FLAG`. Options: `--duration`, `--scenes`,
`--min-overlap`, `--base|--overlay|--auto`, `--wait-secs`, `--allow-relaunch`.

## Standalone usage

```sh
cd Runner/suites/Multimedia/Graphics/Weston_Glmark2_Concurrency
./run.sh --duration 5
cat Weston_Glmark2_Concurrency.res
```

Standalone runs need coreutils `stdbuf` to keep the `weston-simple-egl` FPS lines when the client is stopped at the deadline. Without it the FPS check is SKIPped (not FAILed) when no FPS line was captured; the glmark2 and overlap checks still run.

## SKIP conditions

- `stdbuf` is missing and `weston-simple-egl` left no FPS line (FPS unobservable); only that check is skipped.
- `glmark2-es2-wayland` is absent after package recovery.
- No Wayland compositor can be adopted or started (`weston_prepare_runtime` or the image runtime helper finds no socket).
- Ubuntu Server (headless), or a graphics mode that does not match the active stack (for example `--base` while the Adreno overlay is active).
- `weston-simple-egl` is absent after package recovery, or no connected DRM connector exists (it presents on the display).

Everything else is a FAIL: non-zero glmark2 exit, a software renderer (llvmpipe, softpipe, ...) or a GPU that is not FD/Turnip/Adreno, a requested scene without FPS and frame time, a missing or non-positive score, an msm/KGSL GPU fault in the run window (`gpu_kernel_log_faults`), and on the overlay stack a glmark2 process that never held `/dev/kgsl-3d0`.

## Build requirement

Base (Mesa freedreno) and overlay (KGSL/Adreno) builds. The graphics stack is chosen with `display_resolve_graphics_mode`: by distribution by default, `--base`, `--overlay` or `--auto` to override.
