# Video_V4L2_Encode_LTR_Validation

Validate long-term reference (LTR) encoding of the V4L2 encoder for AVC and HEVC with LTRCount 1 and 2: SPS reference capacity and slice-header long-term marking and use at the scheduled frames, read with FFmpeg trace_headers. Base and overlay builds.

Level: functional. Build requirement: base or overlay image with the iris (or
venus) encoder and `iris_v4l2_test` (installed, or staged in `APP_FALLBACK_DIR`).
Shared helpers: `Runner/utils/lib_video_er.sh` and `Runner/utils/video_er_client.py`
(python3 standard library: VIDIOC_QUERYCTRL, Annex B parser, test pattern, PSNR).

## What is validated

Each case sets LTRCount and the mark/use schedule (dynamic controls with a `Frame` field), then reads the stream with FFmpeg `trace_headers`:

* AVC: `max_num_ref_frames >= LTRCount`; at least one long-term marking operation (MMCO 3/4/6 or IDR `long_term_reference_flag`) per scheduled mark; at least one long-term reference list modification (idc 2) per scheduled use.
* HEVC: `sps_max_dec_pic_buffering_minus1 >= LTRCount + 1`; `long_term_ref_pics_present_flag = 1`; slice headers with `num_long_term_pics/sps > 0` at least once per scheduled use.
* FFmpeg decodes the stream cleanly; no kernel fault.

FFmpeg is required for the syntax checks; without it the case is a SKIP.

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
| `--ltr-counts` | `LTR_COUNTS` | LTRCount values (default 1 2) |
| `--mark-frames` | `MARK_FRAMES` | frames marked long-term (default 2 10) |
| `--use-frames` | `USE_FRAMES` | frames referencing the LTR (default 6 14) |
| `--timeout` | `TIMEOUT` | per-encode deadline in seconds (default 120) |

## SKIP conditions

No encoder node answers VIDIOC_QUERYCTRL for LTR count (0x9909e8), index (0x9909e9) and use (0x9909ea); `iris_v4l2_test` rejects the control names or the dynamic schedule; FFmpeg absent; `iris_v4l2_test` or python3 absent.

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
