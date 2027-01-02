# Video_Decode_DRC_KPI

KPI of DRC decoding throughput (PRD FR82787).

Build requirement: base and overlay builds (V4L2 stateful decoder, GStreamer with the v4l2 plugin).

## What it checks

The DRC stream (raw stream stamped at `--fps`) is decoded with sync=true: one warm-up decode that must pass the functional check, then `--samples` measured decodes. fps = total frames / "Execution ended after" time. The per-sample table is written to `results/.../drc_kpi.csv` and printed with median, min and max. `--min-fps` is an optional goal; without it the suite PASSes when every sample was valid.

After the paced samples the same stream is decoded `--samples` times unpaced (sync=false, no stamped framerate) and reported as `decode_unpaced_fps` in `drc_kpi_unpaced.csv`; it includes the renegotiation at each size change and has no goal. Per-size-change latency is not reported (an open gap).

## Parameters

| Option | YAML param | Default |
|---|---|---|
| `--sequence` | `DRC_SEQUENCE` | `1080p_720p` |
| `--samples` | `DRC_SAMPLES` | `5` |
| `--frames` | `DRC_FRAMES` | `60` |
| `--fps` | `DRC_FPS` | `30` |
| `--stack` | `VIDEO_STACK` | `auto` |
| `--min-fps` | `DRC_MIN_FPS` | empty |

## SKIP conditions

- no H.264/HEVC hardware decoder, no encoder, or a segment above the decoder size range.

## Standalone usage

```sh
cd Runner/suites/Multimedia/GSTreamer/Video/Video_Decode_DRC_KPI
./run.sh --help
./run.sh
cat Video_Decode_DRC_KPI.res
```

No LAVA, network or controller is needed. Evidence (streams, gst-launch logs, kernel log extracts) is kept under `results/Video_Decode_DRC_KPI/`. The result file holds `Video_Decode_DRC_KPI PASS|FAIL|SKIP`; the script always exits 0.

## Image applicability

The codec driver behind the GStreamer `v4l2*dec` elements depends on the image, from meta-qcom packaging:

| Image | Packaging | V4L2 codec driver |
| --- | --- | --- |
| base, `qcom-multimedia-image` | meta-qcom-distro `recipes-products/images/qcom-multimedia-image.bb` (`require qcom-console-image.bb`), no video module package | in-kernel `qcom-iris` (linux-qcom), `venus` on qrb2210 |
| overlay, `qcom-multimedia-proprietary-image` | `qcom-multimedia-proprietary-image.bb` (`require qcom-multimedia-image.bb`, `CORE_IMAGE_BASE_INSTALL += iris-video-dlkm`), meta-qcom `recipes-kernel/iris-video-module/iris-video-dlkm_1.0.29.bb` | out-of-tree `iris_vidc` on qcm6490, qcs9100, qcs8300 and glymur (`ALTERNATIVE_PRIORITY_${PN}-bl-vidc:<machine> = "50"` blacklists the in-kernel driver), in-kernel `qcom-iris` on every other machine (`-bl-vidc` priority 150) |

Both images ship a codec driver, so the suite applies to both, and LAVA runs it on `image_type=both`. Both images install `gstreamer1.0-plugins-good` (`v4l2h264dec`, `v4l2h265dec`, `v4l2vp9dec`) and `gstreamer1.0-plugins-bad` (`fakevideosink`) through `qcom-multimedia-image.bb` `CORE_IMAGE_BASE_INSTALL`. The debug and RT images are not part of the multimedia validation matrix.
