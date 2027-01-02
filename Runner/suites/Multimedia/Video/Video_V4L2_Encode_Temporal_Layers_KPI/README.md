# Video_V4L2_Encode_Temporal_Layers_KPI

Encoder throughput and bitrate with 1 (no hierarchy), 2, 3 and 4 temporal layers.

Workload: generated NV12 moving pattern (`--frames`, default 48, at `--sizes`), VBR
8 Mbit/s target, one `iris_v4l2_test` encode session per sample. Build: the image under
test (base or overlay), reported with the kernel version.

Metrics per codec, size and layer count, after `--warmup` unmeasured runs and `--samples`
measured runs: `fps` = frames / wall time of the whole session (it includes session
setup, so compare layer counts with each other, not with a steady-state rate) and
`bitrate_kbps` of the output stream. Min, median and max are printed, and every sample
is written to `results/.../kpi.csv`.

Every sample must also be a valid hierarchical stream (cycle and base layer checks),
otherwise the measurement is invalid and the case FAILs. No threshold is built in:
`--min-fps N` sets an optional goal for the median fps, 0 only reports.

## Standalone usage

```
./run.sh [--app PATH] [--codecs "avc hevc"] [--sizes 1280x720] [--frames 48]
         [--samples 5] [--warmup 1] [--min-fps 0] [--timeout 300] [--fps 30]
```

YAML params: `APP`, `APP_FALLBACK_DIR`, `CODECS`, `SIZES`, `FRAMES`, `TIMEOUT`, `FPS`,
`SAMPLES`, `WARMUP`, `MIN_FPS`.

## SKIP conditions

python3 or `iris_v4l2_test` absent, no codec device, hierarchical controls not exposed
for a codec, or the size exceeds the reported range.

## Image applicability

The codec driver this suite drives depends on the image, from meta-qcom packaging:

| Image | Packaging | V4L2 codec driver |
| --- | --- | --- |
| base, `qcom-multimedia-image` | meta-qcom-distro `recipes-products/images/qcom-multimedia-image.bb` (`require qcom-console-image.bb`), no video module package | in-kernel `qcom-iris` (linux-qcom), `venus` on qrb2210 |
| overlay, `qcom-multimedia-proprietary-image` | `qcom-multimedia-proprietary-image.bb` (`require qcom-multimedia-image.bb`, `CORE_IMAGE_BASE_INSTALL += iris-video-dlkm`), meta-qcom `recipes-kernel/iris-video-module/iris-video-dlkm_1.0.29.bb` | out-of-tree `iris_vidc` on qcm6490, qcs9100, qcs8300 and glymur (`ALTERNATIVE_PRIORITY_${PN}-bl-vidc:<machine> = "50"` blacklists the in-kernel driver), in-kernel `qcom-iris` on every other machine (`-bl-vidc` priority 150) |

Both images ship a codec driver, so the suite applies to both, and LAVA runs it on `image_type=both`. Neither image packages `iris_v4l2_test` (qualcomm-linux/meta-qcom#1308), so the lab stages it. The debug and RT images are not part of the multimedia validation matrix.
