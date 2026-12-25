# Video_V4L2_Encode_IntraRefresh_Validation

Validate intra refresh (CYCLIC and RANDOM, IntraRefreshPeriod) of the V4L2 encoder: no IDR after frame 0 with a long GOP, and a decode started at frame 4 converges to the PSNR goal within one refresh period. Base and overlay builds.

Level: functional. Build requirement: base or overlay image with the iris (or
venus) encoder and `iris_v4l2_test` (installed, or staged in `APP_FALLBACK_DIR`).
Shared helpers: `Runner/utils/lib_video_er.sh` and `Runner/utils/video_er_client.py`
(python3 standard library: VIDIOC_QUERYCTRL, Annex B parser, test pattern, PSNR).

## What is validated

Each case encodes with a GOP four times longer than the clip, so the only IDR allowed is frame 0, then:

* the parser reports no IDR frame after frame 0;
* FFmpeg (when installed) decodes the whole stream cleanly;
* the stream is cut at frame 4 (parameter sets are kept) and decoded with FFmpeg `output_corrupt`/`showall`; the luma PSNR of the last 3 frames against the source must be at least `--min-psnr`. The PSNR sampling uses every fifth luma sample.
* no kernel fault logged by the codec stack.

Without FFmpeg only the IDR and frame-count checks run.

## Standalone usage

```
cd Runner/suites/Multimedia/Video/Video_V4L2_Encode_IntraRefresh_Validation
./run.sh [options]
```

The result is `Video_V4L2_Encode_IntraRefresh_Validation.res` in the working directory; logs, configs, bitstreams
and statistics are under `results/Video_V4L2_Encode_IntraRefresh_Validation/run-*`. Every step is also printed to
the console. Run `./run.sh --help` for the options; the LAVA YAML passes the
same parameters with the same defaults.

| Option | YAML param | Purpose |
| --- | --- | --- |
| `--app` | `APP` | `iris_v4l2_test` binary |
| `--app-dir` | `APP_FALLBACK_DIR` | staged directory, used when none is installed |
| `--profiles` | `PROFILES` | codec:profile list (default avc:BASELINE hevc:MAIN) |
| `--codecs` | `CODECS` | codec filter (default avc hevc) |
| `--resolutions` | `RESOLUTIONS` | WxH list (default 320x240 1280x720) |
| `--frames` | `FRAMES` | frames per encode, at least 2*period+8 (default 30) |
| `--ir-types` | `IR_TYPES` | refresh types (default CYCLIC RANDOM) |
| `--ir-period` | `IR_PERIOD` | IntraRefreshPeriod (default 8) |
| `--min-psnr` | `MIN_PSNR` | luma PSNR goal in dB after the join (default 25) |
| `--timeout` | `TIMEOUT` | per-encode deadline in seconds (default 120) |

## SKIP conditions

No encoder node answers VIDIOC_QUERYCTRL for intra refresh type (0x9909ed) and period (0x9909ec); `iris_v4l2_test` rejects the control names; `iris_v4l2_test` or python3 absent.

A present encoder that fails the encode with accepted controls, produces a stream
that violates the checks, or logs a kernel fault is a FAIL.

## Control names

The encoder is driven through `iris_v4l2_test` JSON. The V4L2 controls are
detected by id with VIDIOC_QUERYCTRL, the JSON names default to the names of the
internal test plan and can be overridden with the environment variables
`VER_NAME_SLICE_MODE`, `VER_NAME_SLICE_MB`, `VER_NAME_SLICE_BYTES`,
`VER_NAME_IR_TYPE`, `VER_NAME_IR_PERIOD`, `VER_NAME_LTR_COUNT`,
`VER_NAME_LTR_INDEX` and `VER_NAME_USE_LTR`. The spelling accepted by a given
`iris_v4l2_test` build, and the `Frame` field of dynamic controls, still need
confirmation on hardware.
