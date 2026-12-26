# Video_V4L2_Encode_Rotate_Flip_KPI

Measure V4L2 encoder throughput in frames per second unrotated and with rotate 90 after a warm-up, with median, min and max. Base and overlay builds.

Needs the V4L2 encoder with ROTATE, HFLIP and VFLIP controls (qcom iris driver, V4L2_CID_ROTATE/HFLIP/VFLIP via iris_set_rotation and iris_set_flip), `iris_v4l2_test` and python3. The decoded pixels are checked with FFmpeg when it is installed, otherwise with `iris_v4l2_test` on the hardware decoder; the log names the decoder used.

SKIP conditions: no `iris_v4l2_test`; no `/dev/video` encoder node answering VIDIOC_QUERYCTRL for the three controls; the tool rejecting the control names. FAIL: encode error, wrong SPS size, wrong frame count, PSNR below the goal, decode error, kernel faults for iris/venus/vidc/v4l2/vb2.

Direction of a 90 or 270 turn is not fixed by the V4L2 control description, so the pixel check accepts a clockwise or counter-clockwise turn (and either flip/rotate order) and the functional suite requires 90 and 270 to be opposite. The pixel check compares luma only. Control names default to `Rotate`, `HFlip`, `VFlip` and can be set with the environment variables `VRF_NAME_ROTATE`, `VRF_NAME_HFLIP`, `VRF_NAME_VFLIP`. The dynamic suite writes `{"Id": ..., "Value": 1, "Fnum": N}` in `DynamicControls`; a tool that rejects it gives SKIP.

Build: base and overlay images. Logs: `results/Video_V4L2_Encode_Rotate_Flip_KPI/run-*`; result: `Video_V4L2_Encode_Rotate_Flip_KPI.res` in the working directory.

## Standalone usage

```sh
cd Runner/suites/Multimedia/Video/Video_V4L2_Encode_Rotate_Flip_KPI
./run.sh --help
./run.sh --app /usr/bin/iris_v4l2_test
```

| Option | Default | YAML param |
| --- | --- | --- |
| `--app` | installed | `APP` |
| `--app-dir` | unset | `APP_FALLBACK_DIR` |
| `--codecs` | `avc hevc` | `CODECS` (avc hevc) |
| `--resolutions` | `1920x1080` | `RESOLUTIONS` (WxH list) |
| `--frames` | `60` | `FRAMES` (frames per encode) |
| `--samples` | `3` | `SAMPLES` (timed samples per setting) |
| `--min-fps` | `unset` | `MIN_FPS` (optional median goal in fps) |
| `--min-ratio` | `unset` | `MIN_RATIO` (optional rotated/unrotated median ratio goal) |
| `--timeout` | `300` | `TIMEOUT` (per-encode deadline in seconds) |
