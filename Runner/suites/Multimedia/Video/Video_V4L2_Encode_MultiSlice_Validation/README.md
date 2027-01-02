# Video_V4L2_Encode_MultiSlice_Validation

Validate multi-slice encoding of the V4L2 encoder (MAX_MB gives ceil(MBs/N) slices per frame, MAX_BYTES keeps every slice NAL within the limit plus header slack) from the Annex B bitstream, AVC and HEVC, at several resolutions. Base and overlay builds.

Level: functional. Build requirement: base or overlay image with the iris (or
venus) encoder and `iris_v4l2_test` (installed, or staged in `APP_FALLBACK_DIR`).
Shared helpers: `Runner/utils/lib_video_er.sh` and `Runner/utils/video_er_client.py`
(python3 standard library: VIDIOC_QUERYCTRL, Annex B parser, test pattern, PSNR).

## What is validated

Each case encodes a deterministic NV12 clip with iris_v4l2_test and checks the bitstream with the bundled Annex B parser (`Runner/utils/video_er_client.py`):

* MAX_MB: every frame has exactly the expected slice count, printed per case in an `[EXPECT-...]` line with its rule. On upstream stacks it is `ceil(MBs / MaxMacroBlocksPerSlice)` with 16x16 macroblocks.
* MAX_BYTES: no slice NAL exceeds `MaxBytesPerSlice + slack`, and a frame larger than the limit has more than one slice.
* On the downstream msm_vidc driver, the expectation follows that driver's slice rules (video-driver `msm_vidc_adjust_slice_count` and `decide_slice_max_mb`):
  * HEVC counts 32x32 units and AVC 16x16 macroblocks.
  * The per-slice count is raised to at least units/128.
  * The driver encodes a single slice when the frame is narrower than 384 (HEVC) or 192 (AVC) pixels, lower than 128 lines, or larger than 4096 (MAX_MB) or 1920 (MAX_BYTES). Those cases must then show exactly one slice per frame.
* The encoder Level is 5.0, or the highest level below it that the encoder's level menu offers (logged as `[LEVEL]`).
* The frame count matches `--frames`, FFmpeg (when installed) decodes the stream without errors, and the codec stack logged no kernel fault during the encode.

## Standalone usage

```
cd Runner/suites/Multimedia/Video/Video_V4L2_Encode_MultiSlice_Validation
./run.sh [options]
```

The result is `Video_V4L2_Encode_MultiSlice_Validation.res` in the working directory; logs, configs, bitstreams
and statistics are under `results/Video_V4L2_Encode_MultiSlice_Validation/run-*`. Every step is also printed to
the console. Run `./run.sh --help` for the options; the LAVA YAML passes the
same parameters with the same defaults.

| Option | YAML param | Purpose |
| --- | --- | --- |
| `--app` | `APP` | `iris_v4l2_test` binary |
| `--app-dir` | `APP_FALLBACK_DIR` | staged directory, used when none is installed |
| `--profiles` | `PROFILES` | codec:profile list (default avc:BASELINE avc:HIGH hevc:MAIN) |
| `--codecs` | `CODECS` | codec filter (default avc hevc) |
| `--resolutions` | `RESOLUTIONS` | WxH list, add 640x480 and 1920x1080 for the full matrix (default 320x240 1280x720) |
| `--frames` | `FRAMES` | frames per encode (default 30) |
| `--slices-target` | `SLICES_TARGET` | target slices per frame (default 4) |
| `--slice-bytes` | `SLICE_BYTES` | MaxBytesPerSlice (default 1200) |
| `--slice-bytes-slack` | `SLICE_BYTES_SLACK` | slice header slack in bytes (default 100) |
| `--timeout` | `TIMEOUT` | per-encode deadline in seconds (default 120) |

## SKIP conditions

No encoder node answers VIDIOC_QUERYCTRL for the multi-slice controls (MAX_MB 0x9909dc, MAX_BYTES 0x9909db, MODE 0x9909dd); `iris_v4l2_test` rejects the control names (see Control names); `iris_v4l2_test` or python3 absent.

A present encoder that fails the encode with accepted controls, produces a stream
that violates the checks, or logs a kernel fault is a FAIL.

## Control names

The encoder is driven through `iris_v4l2_test` JSON. The V4L2 controls are
detected by id with VIDIOC_QUERYCTRL. The JSON names default to the keys
`iris_v4l2_test` maps to V4L2 controls (quic/v4l-video-test-app
`src/V4l2Codec.cpp`): `MultiSliceMode`, `MaxMacroBlocksPerSlice`,
`MaxBytesPerSlice`, `IntraRefreshType`, `IntraRefreshPeriod`, `LTRCount`,
`LTRIndex` and `UseLTR`. The tool turns a key it does not know into control id
0 and reports `FAILED!`. Dynamic controls name their frame with `Fnum`. The
names can be overridden with the environment variables `VER_NAME_SLICE_MODE`,
`VER_NAME_SLICE_MB`, `VER_NAME_SLICE_BYTES`, `VER_NAME_IR_TYPE`,
`VER_NAME_IR_PERIOD`, `VER_NAME_LTR_COUNT`, `VER_NAME_LTR_INDEX` and
`VER_NAME_USE_LTR`.

## Image applicability

The codec driver this suite drives depends on the image, from meta-qcom packaging:

| Image | Packaging | V4L2 codec driver |
| --- | --- | --- |
| base, `qcom-multimedia-image` | meta-qcom-distro `recipes-products/images/qcom-multimedia-image.bb` (`require qcom-console-image.bb`), no video module package | in-kernel `qcom-iris` (linux-qcom), `venus` on qrb2210 |
| overlay, `qcom-multimedia-proprietary-image` | `qcom-multimedia-proprietary-image.bb` (`require qcom-multimedia-image.bb`, `CORE_IMAGE_BASE_INSTALL += iris-video-dlkm`), meta-qcom `recipes-kernel/iris-video-module/iris-video-dlkm_1.0.29.bb` | out-of-tree `iris_vidc` on qcm6490, qcs9100, qcs8300 and glymur (`ALTERNATIVE_PRIORITY_${PN}-bl-vidc:<machine> = "50"` blacklists the in-kernel driver), in-kernel `qcom-iris` on every other machine (`-bl-vidc` priority 150) |

Both images ship a codec driver, so the suite applies to both, and LAVA runs it on `image_type=both`. Neither image packages `iris_v4l2_test` (qualcomm-linux/meta-qcom#1308), so the lab stages it. The debug and RT images are not part of the multimedia validation matrix.
