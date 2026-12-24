# GPU_Pixel_Readback_Validation

An explicit `--binary` must be a readable, nonempty regular file. Its owner
execute bit is added if needed. Invalid overrides FAIL, absent PATH tools SKIP.

Validate hardware GPU rendering through expected-pixel readback without a display.

Yocto uses image-provided tools. Debian, Ubuntu and CentOS may recover missing
mapped commands through the shared package provider, respecting privilege and
image-only/recovery opt-outs. Custom assets still need provisioning.
Missing optional evidence produces SKIP, an observed
mismatch or malformed evidence produces FAIL. Logs are retained under
`results/GPU_Pixel_Readback_Validation/run-*` and the result is `GPU_Pixel_Readback_Validation.res` in the working directory.

Run `./run.sh --help` for options. Supply expected values from the build or job,
never derive them from the running target being checked.

| Option | Default | Purpose |
| --- | --- | --- |
| `--binary` | `unset` | Image-provided egl-readback executable, otherwise PATH discovery |
| `--expected-node` | `unset` | Optional exact render-node expectation for the helper-selected device |
| `--timeout` | `120` | Maximum render-helper runtime in seconds |

Uses the public qcom-buildroot `egl-readback` helper when the image or
`--binary` provides it. It renders through GBM/EGL/GLES and checks
triangle/background pixels plus the final frame, choosing its own MSM render
node. `--expected-node` checks the actual selected device, it does not redirect
that helper.

Without `egl-readback`, the suite runs the bundled `Runner/utils/gles_readback.py`
client with the image's `python3`, `libgbm.so.1`, `libEGL.so.1` and
`libGLESv2.so.2` (Mesa freedreno on the base image). It opens the render node
owned by the `msm` DRM driver (or `--expected-node`), creates a surfaceless
GLES2 context, renders a triangle into an RGBA8 framebuffer and reads it back.
The first frame must match the scene at every pixel, and each of the 120 loop
frames must show its own per-frame colors at a triangle and a background
pixel, so stale or dropped frames fail. The loop rate is logged.

On the overlay image KGSL drives the GPU (`/dev/kgsl-3d0`). The msm driver
then binds only the display, as the KMS-only `msm-kms` card node, and no msm
render node exists. The suite then always runs the bundled client on that
card node: GBM uses the image's msm GBM backend and the Adreno EGL and GLES
libraries render through KGSL. Besides the same pixel and frame-loop checks,
the render must hold `/dev/kgsl-3d0` open and `GL_RENDERER` must name Adreno.
Without a surfaceless EGL context the client makes the context current on a
pbuffer. A board with neither a msm render node nor `/dev/kgsl-3d0` skips.

Software renderers, incomplete output and GPU faults fail. GPU faults are the
msm and KGSL drivers' fault, hang, timeout, GPU/GMU error and oops reports
logged during the render; earlier boot messages are retained for reference
only. The suite never
installs packages, compiles code or starts a compositor.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
