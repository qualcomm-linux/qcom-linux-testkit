# Video_V4L2_Encode_Error_Resilience_Stability

Stability of multi-slice V4L2 encoding: repeated AVC and HEVC encodes across resolutions, every stream checked for the expected slice count, with file descriptor, process, codec device and kernel log health checked across the run. Base and overlay builds.

Level: stability. Build requirement: base or overlay image with the iris (or
venus) encoder and `iris_v4l2_test` (installed, or staged in `APP_FALLBACK_DIR`).
Shared helpers: `Runner/utils/lib_video_er.sh` and `Runner/utils/video_er_client.py`
(python3 standard library: VIDIOC_QUERYCTRL, Annex B parser, test pattern, PSNR).

## What is validated

Each iteration encodes with MaxMacroBlocksPerSlice and checks frame count and exactly `ceil(MBs/N)` slices per frame. The first failing iteration is reported. After the run the suite checks that the runner's open file descriptors and the system process count did not grow, that the codec device is still the bound unique codec device, and that the codec stack logged no kernel fault. MemAvailable and Slab are printed per iteration as information only: they are system-wide counters and are not a pass gate. A per-iteration table is printed to the console.

## Standalone usage

```
cd Runner/suites/Multimedia/Video/Video_V4L2_Encode_Error_Resilience_Stability
./run.sh [options]
```

The result is `Video_V4L2_Encode_Error_Resilience_Stability.res` in the working directory; logs, configs, bitstreams
and statistics are under `results/Video_V4L2_Encode_Error_Resilience_Stability/run-*`. Every step is also printed to
the console. Run `./run.sh --help` for the options; the LAVA YAML passes the
same parameters with the same defaults.

| Option | YAML param | Purpose |
| --- | --- | --- |
| `--app` | `APP` | `iris_v4l2_test` binary |
| `--app-dir` | `APP_FALLBACK_DIR` | staged directory, used when none is installed |
| `--codecs` | `CODECS` | codec filter, iterations rotate over the list (default avc hevc) |
| `--resolutions` | `RESOLUTIONS` | WxH list, iterations rotate over the list (default 320x240 1280x720) |
| `--frames` | `FRAMES` | frames per encode (default 30) |
| `--slices-target` | `SLICES_TARGET` | slices per frame (default 4) |
| `--iterations` | `ITERATIONS` | encode iterations (default 20) |
| `--duration` | `DURATION` | optional time bound in seconds, 0 = off (default 0) |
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
