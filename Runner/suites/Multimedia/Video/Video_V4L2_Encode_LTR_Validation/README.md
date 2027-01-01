# Video_V4L2_Encode_LTR_Validation

Validate long-term reference (LTR) encoding of the V4L2 encoder for AVC and HEVC with every LTRCount from 1 to the queried control maximum: SPS reference capacity and slice-header long-term marking and use at the scheduled frames, read from the parameter sets and slice headers by the suite's own parser (no FFmpeg needed). Base and overlay builds.

Level: functional. Build requirement: base or overlay image with the iris (or
venus) encoder and `iris_v4l2_test` (installed, or staged in `APP_FALLBACK_DIR`).
Shared helpers: `Runner/utils/lib_video_er.sh` and `Runner/utils/video_er_client.py`
(python3 standard library: VIDIOC_QUERYCTRL, Annex B parser, SPS/PPS/slice header
parser, test pattern, PSNR).

## What is validated

Each case sets LTRCount and the mark/use schedule (dynamic controls with a `Frame` field), then reads the SPS, PPS and slice headers with `video_er_client.py ltr`:

* AVC: `max_num_ref_frames >= LTRCount`; at least one long-term marking operation (MMCO 3 or 6, or IDR `long_term_reference_flag`) per scheduled mark; at least one long-term reference list modification (idc 2) per scheduled use.
* HEVC: `sps_max_dec_pic_buffering_minus1 >= LTRCount + 1`; `long_term_ref_pics_present_flag = 1`; pictures whose slice header has `num_long_term_sps + num_long_term_pics > 0` at least once per scheduled use.
* No kernel fault; when FFmpeg is installed, it decodes the stream cleanly.

The header parser is checked against FFmpeg `trace_headers`. FFmpeg is optional: no qcom image
ships it, so without it the decode check is not run and the PASS line says so. A header the
parser cannot read is a FAIL.

## Standalone usage

```
cd Runner/suites/Multimedia/Video/Video_V4L2_Encode_LTR_Validation
./run.sh [options]
```

The result is `Video_V4L2_Encode_LTR_Validation.res` in the working directory; logs, configs, bitstreams
and statistics are under `results/Video_V4L2_Encode_LTR_Validation/run-*`. Every step is also printed to
the console. Run `./run.sh --help` for the options; the LAVA YAML passes the
same parameters with the same defaults.

| Option | YAML param | Purpose |
| --- | --- | --- |
| `--app` | `APP` | `iris_v4l2_test` binary |
| `--app-dir` | `APP_FALLBACK_DIR` | staged directory, used when none is installed |
| `--profiles` | `PROFILES` | codec:profile list (default avc:HIGH hevc:MAIN) |
| `--codecs` | `CODECS` | codec filter (default avc hevc) |
| `--resolutions` | `RESOLUTIONS` | WxH list (default 320x240 1280x720) |
| `--frames` | `FRAMES` | frames per encode (default 30) |
| `--ltr-counts` | `LTR_COUNTS` | LTRCount values, `auto` (default) runs 1 up to the queried `V4L2_CID_MPEG_VIDEO_LTR_COUNT` maximum (2 on HFI gen2, 4 on gen1); a count outside the range is a SKIP |
| `--mark-frames` | `MARK_FRAMES` | frames marked long-term (default 2 10) |
| `--use-frames` | `USE_FRAMES` | frames referencing the LTR (default 6 14) |
| `--timeout` | `TIMEOUT` | per-encode deadline in seconds (default 120) |

## SKIP conditions

No encoder node answers VIDIOC_QUERYCTRL for LTR count (0x9909e8), index (0x9909e9) and use (0x9909ea); `iris_v4l2_test` rejects the control names or the dynamic schedule; `iris_v4l2_test` or python3 absent.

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
