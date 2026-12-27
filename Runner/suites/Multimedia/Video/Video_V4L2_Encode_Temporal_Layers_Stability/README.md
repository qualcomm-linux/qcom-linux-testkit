# Video_V4L2_Encode_Temporal_Layers_Stability

Bounded repetition of hierarchical-P encode, temporal-id check and base layer decode on
the V4L2 codec. Iteration i uses codec `CODECS[i % n]`, layer count `2 + i%3`, and every
fourth iteration starts with 4 layers and drops to 2 or 3 mid-stream (msm_vidc
caps a dynamic layer count at the count the session started with). The first size of `--sizes` is used.

Per iteration: the case passes (cycle, frame count, base layer decode), no codec kernel
fault is logged, no `iris_v4l2_test` process is left, the test shell holds no more file
descriptors than at the start, and the codec device stays bound. MemAvailable and Slab
are printed per iteration but not gated, they are system wide. The first failing
iteration stops the run and is reported with its evidence.

## Standalone usage

```
./run.sh [--app PATH] [--codecs "avc hevc"] [--sizes 1280x720] [--frames 48]
         [--iterations 6] [--duration 0] [--timeout 300] [--fps 30]
```

`--duration N` runs for N seconds instead of a fixed iteration count. YAML params: `APP`,
`APP_FALLBACK_DIR`, `CODECS`, `SIZES`, `FRAMES`, `TIMEOUT`, `FPS`, `ITERATIONS`, `DURATION`.

## SKIP conditions

python3 or `iris_v4l2_test` absent, no codec device, or no listed codec exposes the
hierarchical coding controls.

## Image applicability

The codec driver this suite drives depends on the image, from meta-qcom packaging:

| Image | Packaging | V4L2 codec driver |
| --- | --- | --- |
| base, `qcom-multimedia-image` | meta-qcom-distro `recipes-products/images/qcom-multimedia-image.bb` (`require qcom-console-image.bb`), no video module package | in-kernel `qcom-iris` (linux-qcom), `venus` on qrb2210 |
| overlay, `qcom-multimedia-proprietary-image` | `qcom-multimedia-proprietary-image.bb` (`require qcom-multimedia-image.bb`, `CORE_IMAGE_BASE_INSTALL += iris-video-dlkm`), meta-qcom `recipes-kernel/iris-video-module/iris-video-dlkm_1.0.29.bb` | out-of-tree `iris_vidc` on qcm6490, qcs9100, qcs8300 and glymur (`ALTERNATIVE_PRIORITY_${PN}-bl-vidc:<machine> = "50"` blacklists the in-kernel driver), in-kernel `qcom-iris` on every other machine (`-bl-vidc` priority 150) |

Both images ship a codec driver, so the suite applies to both, and LAVA runs it on `image_type=both`. Neither image packages `iris_v4l2_test` (qualcomm-linux/meta-qcom#1308), so the lab stages it. The debug and RT images are not part of the multimedia validation matrix.
