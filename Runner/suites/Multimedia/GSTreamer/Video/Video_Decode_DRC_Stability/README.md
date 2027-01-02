# Video_Decode_DRC_Stability

Stability validation of DRC: repeated decodes of one DRC stream (PRD FR82787).

Build requirement: base and overlay builds (V4L2 stateful decoder, GStreamer with the v4l2 plugin).

## What it checks

The stream is built once, then decoded `ITERATIONS` times (or for `DURATION` seconds). Every iteration must show the ordered caps transitions and exact frame counts; the first failing iteration is reported. A resource snapshot is taken after every iteration. Iteration 1 is the warm-up; file handles and tasks are compared from its end to the last iteration (`system_resource_growth`), and kernel-held memory is judged on its trend over the iterations (`system_resource_trend_growth`, steady growth only when median and trimmed mean both exceed `--mem-growth-kb`). With fewer than 3 iterations growth is not judged. MemAvailable is reported only. No leftover gst-launch processes and no codec driver faults in the kernel log window of the run (`kernel_log_window_faults`, iris/venus/vidc).

## Parameters

| Option | YAML param | Default |
|---|---|---|
| `--sequence` | `DRC_SEQUENCE` (null: not passed) | `1080p_2160p_1080p`; `720p_1080p_720p` on a target whose decoder or encoder stops below 2160p (logged with the limit). A sequence you pass is used as given. |
| `--iterations` | `ITERATIONS` | `10` |
| `--duration` | `DURATION` | `0` (iterations) |
| `--frames` | `DRC_FRAMES` | `30` |
| `--stack` | `VIDEO_STACK` | `auto` |
| `--timeout` | `DRC_TIMEOUT` | `180` |
| `--mem-growth-kb` | | `20480` (kernel_kb growth over the run, judged as a trend, both median and trimmed mean must exceed it) |
| `--file-growth`, `--task-growth` | | `256`, `64` |

## SKIP conditions

- no H.264/HEVC hardware decoder, no encoder, or a segment of the chosen sequence above the decoder or encoder size range.

An encoder that does not finish building the stream within `--timeout` is a FAIL (the encoder hung), with the tail of its log and the codec driver's kernel lines on the console.

## Standalone usage

```sh
cd Runner/suites/Multimedia/GSTreamer/Video/Video_Decode_DRC_Stability
./run.sh --help
./run.sh
cat Video_Decode_DRC_Stability.res
```

No LAVA, network or controller is needed. Evidence (streams, gst-launch logs, kernel log extracts) is kept under `results/Video_Decode_DRC_Stability/`. The result file holds `Video_Decode_DRC_Stability PASS|FAIL|SKIP`; the script always exits 0.

## Image applicability

The codec driver behind the GStreamer `v4l2*dec` elements depends on the image, from meta-qcom packaging:

| Image | Packaging | V4L2 codec driver |
| --- | --- | --- |
| base, `qcom-multimedia-image` | meta-qcom-distro `recipes-products/images/qcom-multimedia-image.bb` (`require qcom-console-image.bb`), no video module package | in-kernel `qcom-iris` (linux-qcom), `venus` on qrb2210 |
| overlay, `qcom-multimedia-proprietary-image` | `qcom-multimedia-proprietary-image.bb` (`require qcom-multimedia-image.bb`, `CORE_IMAGE_BASE_INSTALL += iris-video-dlkm`), meta-qcom `recipes-kernel/iris-video-module/iris-video-dlkm_1.0.29.bb` | out-of-tree `iris_vidc` on qcm6490, qcs9100, qcs8300 and glymur (`ALTERNATIVE_PRIORITY_${PN}-bl-vidc:<machine> = "50"` blacklists the in-kernel driver), in-kernel `qcom-iris` on every other machine (`-bl-vidc` priority 150) |

Both images ship a codec driver, so the suite applies to both, and LAVA runs it on `image_type=both`. Both images install `gstreamer1.0-plugins-good` (`v4l2h264dec`, `v4l2h265dec`, `v4l2vp9dec`) and `gstreamer1.0-plugins-bad` (`fakevideosink`) through `qcom-multimedia-image.bb` `CORE_IMAGE_BASE_INSTALL`. The debug and RT images are not part of the multimedia validation matrix.
