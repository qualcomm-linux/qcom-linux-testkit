# GLES_Feature_Readback_Validation

Functional validation of GLES features on the real GPU. Every scene is
rendered off-screen into a 64x64 RGBA8 texture framebuffer and verified with
`glReadPixels` against pixels computed from the scene definition (exact
colours, barycentric interpolation, sRGB transfer functions, texel selection by
LOD), never against a stored image. No display, compositor or network is used.

Build requirement: base image (msm render node, Mesa freedreno) or overlay
image (KGSL with the Adreno EGL).

## Scenes (19)

| Scene | Checks |
| --- | --- |
| `simple_vertex_shader` | uniform-scaled vertex shader, exact 1024 px coverage |
| `multicolor_triangle` | per-vertex colours interpolate to the barycentric value (+-4) |
| `triangle_frame_loop` | `--loop-frames` frames (default 300), each with its own colour read back inside and outside the triangle |
| `indexed_draw` | `glDrawElements` with ushort indices and an index offset, two quads of 2048 px |
| `vertex_buffer_objects` | `glBufferData`, `glBufferSubData` update and redraw |
| `point_sprite` | `gl_PointSize` and `gl_PointCoord` gradient over a 16 px sprite |
| `texture2d` | 2x2 texture quadrants exact |
| `texture_wrap_modes` | REPEAT, CLAMP_TO_EDGE, MIRRORED_REPEAT texel selection |
| `mipmap_lod` | per-level colours chosen at LOD 0 to 3, `glGenerateMipmap` of a solid level |
| `cubemap` | six faces return their own colour for the six axis directions |
| `multitexture` | two texture units modulate to the product colour |
| `depth_test` | depth renderbuffer keeps the nearer fragment, disabled test lets the later draw win |
| `vertex_lighting` | per-vertex diffuse N.L within 3 levels for three light directions |
| `vertex_texture_fetch` | heightmap sampled in the vertex shader displaces a terrain edge |
| `texture3d` (ES3) | 3D texture slice selected by the r coordinate |
| `srgb_fbo` (ES3) | SRGB8_ALPHA8 encode on write and decode on sample (+-2) |
| `multiple_render_targets` (ES3) | `glDrawBuffers` with four attachments, each read back |
| `instancing` (ES3) | `glDrawArraysInstanced`, `gl_InstanceID` fills four quadrants |
| `transform_feedback` (ES3) | two ping-pong transform-feedback passes, exact floats |

Each scene is its own testcase line (`scene <name>: ...`) and a row of
`scenes.tsv` in the retained evidence. Scenes that need ES 3.0 SKIP
individually when the context is ES 2.x. A scene whose entry point or
capability is absent (for example no vertex texture units, point size below 16)
SKIPs. A GL error, a pixel mismatch, a software renderer, a missing KGSL or
msm identity or an msm/KGSL kernel fault in the render window FAILs.

## Standalone usage

```
cd Runner/suites/Multimedia/Graphics/GLES_Feature_Readback_Validation
./run.sh [--expected-node /dev/dri/renderD128] [--timeout 300] \
         [--scenes texture2d,cubemap] [--loop-frames 300]
cat GLES_Feature_Readback_Validation.res
```

The LAVA YAML parameters `EXPECTED_NODE`, `TIMEOUT`, `SCENES` and
`LOOP_FRAMES` map to the options with the same defaults. Logs are retained
under `results/GLES_Feature_Readback_Validation/run-*` (`scenes.log`,
`scenes.tsv`, `kernel-window.log`).

Device selection matches `GPU_Pixel_Readback_Validation`: the msm render node
on the base image, otherwise the `msm-kms` card node with `/dev/kgsl-3d0` held
open and an Adreno `GL_RENDERER` on the overlay image. The suite SKIPs when
neither a msm render node nor `/dev/kgsl-3d0` exists, when python3 or the
bundled clients are missing, or when libgbm, libEGL or libGLESv2 cannot be
loaded.

The client is `Runner/utils/gles_feature_scenes.py`, built on the GBM/EGL
helpers of `Runner/utils/gles_readback.py` (an ES3 context is tried first, then
ES2).

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
