# Video_V4L2_Encode_Rotate_Flip_Concurrency

Run several V4L2 encoder sessions at once with different rotation and flip settings, one unrotated, and verify each output. Base and overlay builds.

Needs the V4L2 encoder with ROTATE, HFLIP and VFLIP controls (qcom iris driver, V4L2_CID_ROTATE/HFLIP/VFLIP via iris_set_rotation and iris_set_flip), `iris_v4l2_test` and python3. The decoded pixels are checked with FFmpeg when it is installed, otherwise with `iris_v4l2_test` on the hardware decoder; the log names the decoder used.

SKIP conditions: no `iris_v4l2_test`; no `/dev/video` encoder node answering VIDIOC_QUERYCTRL for the three controls; the tool rejecting the control names. FAIL: encode error, wrong SPS size, wrong frame count, PSNR below the goal, decode error, kernel faults for iris/venus/vidc/v4l2/vb2.

Direction of a 90 or 270 turn is not fixed by the V4L2 control description, so the pixel check accepts a clockwise or counter-clockwise turn (and either flip/rotate order) and the functional suite requires 90 and 270 to be opposite. The pixel check compares luma only. Control names default to `Rotate`, `HFlip`, `VFlip` and can be set with the environment variables `VRF_NAME_ROTATE`, `VRF_NAME_HFLIP`, `VRF_NAME_VFLIP`. The dynamic suite writes `{"Id": ..., "Value": 1, "Fnum": N}` in `DynamicControls`; a tool that rejects it gives SKIP.

Build: base and overlay images. Logs: `results/Video_V4L2_Encode_Rotate_Flip_Concurrency/run-*`; result: `Video_V4L2_Encode_Rotate_Flip_Concurrency.res` in the working directory.

## Standalone usage

```sh
cd Runner/suites/Multimedia/Video/Video_V4L2_Encode_Rotate_Flip_Concurrency
./run.sh --help
./run.sh --app /usr/bin/iris_v4l2_test
```

| Option | Default | YAML param |
| --- | --- | --- |
| `--app` | installed | `APP` |
| `--app-dir` | unset | `APP_FALLBACK_DIR` |
| `--codecs` | `avc hevc` | `CODECS` (avc hevc) |
| `--resolutions` | `1280x720` | `RESOLUTIONS` (WxH list) |
| `--frames` | `20` | `FRAMES` (frames per encode) |
| `--workers` | `3` | `WORKERS` (overlapping sessions 2..8) |
| `--mix` | `0:0:0 90:0:0 180:1:0 270:0:1` | `MIX` (rotate:hflip:vflip per worker, round robin) |
| `--min-psnr` | `25` | `MIN_PSNR` (luma PSNR goal in dB) |
| `--timeout` | `300` | `TIMEOUT` (per-encode deadline in seconds) |

## Known limits

- The rotate direction and flip order are learned on the first rotated case and then checked for consistency only; the direction the iris firmware implements is not asserted (open gap).
- Descriptor, memory and slab figures describe the run.sh shell and system-wide counters, they are reported and not a driver leak gate; use the debug build kmemleak for that.
