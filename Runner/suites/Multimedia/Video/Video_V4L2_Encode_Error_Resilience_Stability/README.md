# Video_V4L2_Encode_Error_Resilience_Stability

Stability of multi-slice V4L2 encoding: repeated AVC and HEVC encodes across resolutions, every AVC stream checked for the exact slice count and every HEVC stream for a constant per-frame count within the model bound, with file descriptor, process, codec device and kernel log health checked across the run. Base and overlay builds.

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

## HEVC slice check

The exact HEVC slice count is asserted by Video_V4L2_Encode_MultiSlice_Validation. Here a HEVC stream must carry one constant slice count per frame, never above ceil(MBs/N), and at least 2 on frames of 3000+ MBs (LAVA on five boards gave 1 slice at 320x240 and 2 at 1280x720, not 4). AVC stays exact.
