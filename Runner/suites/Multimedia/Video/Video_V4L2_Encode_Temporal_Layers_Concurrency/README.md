# Video_V4L2_Encode_Temporal_Layers_Concurrency

Overlapping hierarchical-P encoder sessions on the V4L2 codec (iris or venus), as a
product runs a recording together with a video call.

Scenarios per size: `same-<codec>` (N sessions of one codec), `load-<codec>` (the same
with one CPU busy loop per CPU) and `mixed` (AVC and HEVC sessions together, when both
are in `--codecs`). Session i uses layer count `2 + i%3` and its own files.

Assertions: every session exits cleanly, its stream has the temporal-id cycle of its
own layer count (sessions did not share layer state), its base layer holds
`FRAMES/2^(L-1)` frames and decodes, and no codec kernel fault is logged in the
window. A driver refusing a further session is a FAIL, the codec supports several.
Start and end epochs of the sessions are printed per group.

## Standalone usage

```
./run.sh [--app PATH] [--codecs "avc hevc"] [--sizes 1280x720] [--frames 48]
         [--workers 2] [--bg-load 1] [--timeout 300] [--fps 30]
```

YAML params: `APP`, `APP_FALLBACK_DIR`, `CODECS`, `SIZES`, `FRAMES`, `TIMEOUT`, `FPS`,
`WORKERS`, `BG_LOAD`.

## SKIP conditions

python3 or `iris_v4l2_test` absent, no codec device, hierarchical controls not exposed
for a codec, or the size or layer count exceeds the reported range.

## Image applicability

The codec driver this suite drives depends on the image, from meta-qcom packaging:

| Image | Packaging | V4L2 codec driver |
| --- | --- | --- |
| base, `qcom-multimedia-image` | meta-qcom-distro `recipes-products/images/qcom-multimedia-image.bb` (`require qcom-console-image.bb`), no video module package | in-kernel `qcom-iris` (linux-qcom), `venus` on qrb2210 |
| overlay, `qcom-multimedia-proprietary-image` | `qcom-multimedia-proprietary-image.bb` (`require qcom-multimedia-image.bb`, `CORE_IMAGE_BASE_INSTALL += iris-video-dlkm`), meta-qcom `recipes-kernel/iris-video-module/iris-video-dlkm_1.0.29.bb` | out-of-tree `iris_vidc` on qcm6490, qcs9100, qcs8300 and glymur (`ALTERNATIVE_PRIORITY_${PN}-bl-vidc:<machine> = "50"` blacklists the in-kernel driver), in-kernel `qcom-iris` on every other machine (`-bl-vidc` priority 150) |

Both images ship a codec driver, so the suite applies to both, and LAVA runs it on `image_type=both`. Neither image packages `iris_v4l2_test` (qualcomm-linux/meta-qcom#1308), so the lab stages it. The debug and RT images are not part of the multimedia validation matrix.
