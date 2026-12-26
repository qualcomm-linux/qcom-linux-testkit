# Camera_Encode_RateControl_Libcamera_Concurrency

Concurrency suite for camera-sourced H.264/H.265 rate control (PRD PR77440). Base image; needs a
libcamera camera, `libcamerasrc` and the V4L2 encoder elements. Helpers live in
`Runner/utils/lib_camera_ratecontrol.sh`.

Runs the first case solo, then again while `--decode-clients` (`LCR_DECODE_CLIENTS`, default 1) parallel clients loop hardware decode of a clip the suite encodes first. Both encodes must pass, every decode client must complete at least one run and every run must exit 0.

## Parameters

| Option | YAML param | Default | Meaning |
|---|---|---|---|
| `--cases` | `LCR_CASES` | h264 CBR VGA 1 Mbps high, h264 VBR 720p 3 Mbps high, h265 CBR 720p 3 Mbps main, h265 VBR 1080p 6 Mbps main, h264 MBR 720p 3 Mbps high | `codec:mode:res:bitrate[:profile]`, blank or comma separated. res is `vga`, `720p`, `1080p`, `uhd` or `WxH` |
| `--duration` | `LCR_DURATION` | 20 | seconds per case (the 60 s and 300 s rows are selectable) |
| `--fps` | `LCR_FPS` | 30 | requested frame rate |
| `--cbr-tol` | `LCR_CBR_TOL_PCT` | 25 | CBR average within +/- percent of target |
| `--vbr-tol` | `LCR_VBR_TOL_PCT` | 30 | VBR average at most this percent above target (under-use is legal) |
| `--mbr-tol` | `LCR_MBR_TOL_PCT` | 10 | MBR average at most this percent above target |
| `--fps-tol` | `LCR_FPS_TOL_PCT` | 15 | delivered rate within +/- percent of requested |
| `--min-frame-pct` | `LCR_MIN_FRAME_PCT` | 80 | frames needed as percent of duration x fps |
| `--gap-factor` | `LCR_GAP_FACTOR` | 3 | largest pts gap, in frame intervals |
| `--decode-clients` | `LCR_DECODE_CLIENTS` | 1 | parallel decode clients |

The tolerances are parameters; their defaults are not yet derived from LAVA data on several boards
(see the PR body).

## Standalone usage

```sh
cd Runner/suites/Multimedia/GSTreamer/Video/Camera_Encode_RateControl_Libcamera_Concurrency
./run.sh --duration 20 --cases "h264:cbr:720p:3000000:high"
cat Camera_Encode_RateControl_Libcamera_Concurrency.res
```

The runner needs no LAVA, controller or network. It prints each case (pipeline, measured values and
verdict) to stdout and keeps logs and tables under `results/Camera_Encode_RateControl_Libcamera_Concurrency/`. Option names map one-to-one to the
YAML parameters above. A bad option publishes `Camera_Encode_RateControl_Libcamera_Concurrency FAIL` in `Camera_Encode_RateControl_Libcamera_Concurrency.res`.

## SKIP conditions

`gst-launch-1.0` or `gst-inspect-1.0` missing, `libcamerasrc` not installed, `cam` missing or `cam -l`
listing no camera, the encoder element missing, the size not negotiated by the camera in a 4 s probe,
MBR not in the encoder `video_bitrate_mode` menu (MBR rows). The suite never FAILs for an absent
camera. A present camera or encoder that misbehaves FAILs.
