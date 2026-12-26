# Video_V4L2_Encode_Error_Resilience_KPI

Encode throughput KPI of the V4L2 encoder with multi-slice enabled: one warm-up and several samples per codec and resolution, median, min and max frames per second reported in a table under results. Base and overlay builds.

Level: kpi. Build requirement: base or overlay image with the iris (or
venus) encoder and `iris_v4l2_test` (installed, or staged in `APP_FALLBACK_DIR`).
Shared helpers: `Runner/utils/lib_video_er.sh` and `Runner/utils/video_er_client.py`
(python3 standard library: VIDIOC_QUERYCTRL, Annex B parser, test pattern, PSNR).

## What is validated

Workload: AVC High and HEVC Main, CBR 4 Mbps, low delay, MAX_MB multi-slice. Every sample is a full `iris_v4l2_test` run whose stream is verified (frame count and slice count) before its time counts, so a sample of an invalid encode is a FAIL. Metric: frames / wall time of the tool run (includes open and close), in fps; the table with min, median and max per case is printed and written to `results/<suite>-summary.txt` and the samples to `results/<suite>.csv`. A supplied `--min-fps` goal fails a case whose median is lower; without it the suite passes when all measurements are valid. No threshold is built in.

## Standalone usage

```
cd Runner/suites/Multimedia/Video/Video_V4L2_Encode_Error_Resilience_KPI
./run.sh [options]
```

The result is `Video_V4L2_Encode_Error_Resilience_KPI.res` in the working directory; logs, configs, bitstreams
and statistics are under `results/Video_V4L2_Encode_Error_Resilience_KPI/run-*`. Every step is also printed to
the console. Run `./run.sh --help` for the options; the LAVA YAML passes the
same parameters with the same defaults.

| Option | YAML param | Purpose |
| --- | --- | --- |
| `--app` | `APP` | `iris_v4l2_test` binary |
| `--app-dir` | `APP_FALLBACK_DIR` | staged directory, used when none is installed |
| `--codecs` | `CODECS` | codec list (default avc hevc) |
| `--resolutions` | `RESOLUTIONS` | WxH list (default 320x240 1280x720) |
| `--frames` | `FRAMES` | frames per encode, raise to 120 or more for a stable rate (default 30) |
| `--slices-target` | `SLICES_TARGET` | slices per frame (default 4) |
| `--samples` | `SAMPLES` | reported samples after one warm-up (default 5) |
| `--min-fps` | `MIN_FPS` | optional median goal in frames per second, unset = none (default ) |
| `--timeout` | `TIMEOUT` | per-encode deadline in seconds (default 120) |

## SKIP conditions

No encoder node answers VIDIOC_QUERYCTRL for multi-slice mode and MAX_MB; `iris_v4l2_test` rejects the control names; `iris_v4l2_test`, python3 or a readable kernel log absent.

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
