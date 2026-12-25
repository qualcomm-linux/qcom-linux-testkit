# Video_V4L2_Encode_MultiSlice_Validation

Validate multi-slice encoding of the V4L2 encoder (MAX_MB gives ceil(MBs/N) slices per frame, MAX_BYTES keeps every slice NAL within the limit plus header slack) from the Annex B bitstream, AVC and HEVC, at several resolutions. Base and overlay builds.

Level: functional. Build requirement: base or overlay image with the iris (or
venus) encoder and `iris_v4l2_test` (installed, or staged in `APP_FALLBACK_DIR`).
Shared helpers: `Runner/utils/lib_video_er.sh` and `Runner/utils/video_er_client.py`
(python3 standard library: VIDIOC_QUERYCTRL, Annex B parser, test pattern, PSNR).

## What is validated

Each case encodes a deterministic NV12 clip with iris_v4l2_test and checks the bitstream with the bundled Annex B parser (`Runner/utils/video_er_client.py`):

* MAX_MB: every frame has exactly `ceil(MBs / MaxMacroBlocksPerSlice)` slices, MBs being 16x16 macroblocks of the frame.
* MAX_BYTES: no slice NAL exceeds `MaxBytesPerSlice + slack`, and a frame larger than the limit has more than one slice.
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
detected by id with VIDIOC_QUERYCTRL, the JSON names default to the names of the
internal test plan and can be overridden with the environment variables
`VER_NAME_SLICE_MODE`, `VER_NAME_SLICE_MB`, `VER_NAME_SLICE_BYTES`,
`VER_NAME_IR_TYPE`, `VER_NAME_IR_PERIOD`, `VER_NAME_LTR_COUNT`,
`VER_NAME_LTR_INDEX` and `VER_NAME_USE_LTR`. The spelling accepted by a given
`iris_v4l2_test` build, and the `Frame` field of dynamic controls, still need
confirmation on hardware.
