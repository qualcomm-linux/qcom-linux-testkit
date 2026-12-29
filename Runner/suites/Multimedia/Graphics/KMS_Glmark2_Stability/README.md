Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.

SPDX-License-Identifier: BSD-3-Clause-Clear

# KMS_Glmark2_Stability

Stability: `--iterations N` (default 3) runs per variant. Each iteration must pass the functional checks, leave no glmark2 process and keep the card bound to msm. Score CV per variant must stay within `--max-cv` (default 10 percent; with one iteration it is not evaluated). Resource growth is gated, see Resource health.

## Overview

Runs `glmark2-es2-drm` straight on the msm KMS display. Weston is stopped the
way KMSCube does (`weston_stop`) and restored with `weston_restore_runtime`
on exit, including on HUP/INT/TERM, then `wayland_connection_ok` must succeed.
The DRM card and connector come from `display_select_primary_drm_device` and
`display_select_primary_connector`. Scenes (default `build`, `texture`,
`shading`, `bump`) each run with `:duration=5.0`. Two variants run: onscreen and
`--off-screen`.

Each run must exit 0, report a hardware `GL_RENDERER` (llvmpipe, softpipe and
swrast FAIL), a numeric `glmark2 Score`, one non-zero FPS line per scene and no
GPU or KMS kernel fault (`gpu_kernel_log_faults` and the msm/dpu fault filter on
the run's kernel-log window). On the overlay (KGSL) build the renderer must be
Adreno and `/dev/kgsl-3d0` must be held open by glmark2 during the run. For the
onscreen variant the CRTC mode read from debugfs (`drm_debugfs_output_mode`)
must equal the mode glmark2 drives: `native-state-drm.cpp` picks the connector
mode with the largest area, which is the connector preferred mode on normal
panels (both are printed). When debugfs cannot be read the check is reported
as not evaluated.

## Standalone usage

Run on the target as root, from a copy of the testkit:

    cd Runner/suites/Multimedia/Graphics/KMS_Glmark2_Stability
    ./run.sh --iterations 3 --max-cv 10

The verdict is the same as under LAVA; the result is written to `KMS_Glmark2_Stability.res` and
evidence to `results/KMS_Glmark2_Stability/` (glmark2 logs, scene tables, kernel-log windows).

Common options: `--duration`, `--scenes`, `--timeout`, `--binary`, `--variants`
(`onscreen`, `offscreen` or both). YAML params map one to one to these options.

## SKIP conditions

- `glmark2-es2-drm` absent after package recovery;
- no DRM card bound to the msm display driver (`msm_dpu`, `msm_mdss` or `msm`);
- no variant can run: onscreen is selected alone and no connector is connected.
  With both variants and no connected connector, onscreen is recorded as SKIP and
  offscreen still runs.
- Per variant, an unreadable CRTC mode (debugfs not mounted, no CRTC bound) is recorded
  as a SKIP for the mode check, not as a pass. The CRTC mode is sampled every
  second until glmark2 exits. The expected mode is the largest listed mode because
  glmark2 native-state-drm picks it, not the preferred one.

A present but misbehaving feature FAILs. Build: base or overlay image.

## Resource health

Before and after the run `system_resource_snapshot` is taken. The run FAILs
when kernel-held memory grows by more than `--max-kernel-growth-kb` (default
65536), Slab by more than `--max-slab-growth-kb` (default 32768), allocated
file handles by more than 128 or tasks by more than 20; the values are printed.
The ceilings are leak bounds over the whole run (the display runtime stays
stopped meanwhile), not measured limits. MemAvailable is logged only because it
moves with page cache. During every run the glmark2 process is sampled each
second for open fds and threads; the peak of a later iteration may not exceed
the first run of the same variant by more than `--max-child-fd-growth`
(default 4). After every run glmark2 must have exited, the system process count
stay within 20 of baseline and the msm driver stay bound. The score CV needs
`--iterations` of at least 2, otherwise it is recorded as SKIP.
