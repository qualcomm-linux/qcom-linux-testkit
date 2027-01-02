# Camera_QMMF_FPS_KPI

KPI test of the frame rate delivered by `qtiqmmfsrc`, per format and size.

## What it checks

1. The camera service is running and listening, and every format named in `--cases` is in the `qtiqmmfsrc` source pad template.
2. Each case runs `--samples` timed runs of `--duration` seconds. Every sample must negotiate the requested caps. The rate in fps is measured from the buffer timestamps.
3. Per case the median, minimum and maximum rate in fps, the frame time in ms and the longest gap in ms are logged and written to `kpi.tsv`.
4. The median must reach `--min-percent` percent of the requested rate. `--min-percent 0` only reports.

## Prerequisites

- Config 2/overlay image. `qtiqmmfsrc` comes from gst-plugins-imsdk-prop built with the `camera` PACKAGECONFIG, which needs camera-service. The base image has neither, so the result there is SKIP.
- The camera service unit (`qti-cam-server.service`, or `cam-server.service`). It is started when it is inactive and stopped again afterwards, provided the CAMX request manager device `/dev/cam_req_mgr` exists. Without that device, or when systemd skips the unit by its start condition (no video node bound to a camera driver), the result is SKIP when the device tree declares no enabled `qcom,cam-req-mgr` node (the board has no CAMX camera), and FAIL when it declares one (the CAMX kernel module did not load or bind). Its socket (`--server-socket`, default `/run/cam_server/le_cam_socket`) must listen within `--server-wait` seconds.
- A camera sensor connected to the selected camera id.
- `queue`, `identity` and `fakesink` (GStreamer core elements).
- Debian/Ubuntu: missing IMSDK packages are installed through the package provider unless `--install 0`.

## Run

```sh
cd Runner/suites/Multimedia/GSTreamer/Camera/Camera_QMMF_FPS_KPI
./run.sh
./run.sh --cases "NV12:3840x2160@30 NV12_Q08C:3840x2160@30" --samples 5
./run.sh --min-percent 0
```

Options: `--camera ID`, `--cases auto|"FORMAT:WxH@FPS ..."` (FORMAT NV12 or NV12_Q08C), `--duration SEC`, `--samples N`, `--min-percent PCT`, `--server-socket PATH`, `--server-wait SEC`, `--require 0|1`, `--install 0|1`, `--out-dir DIR`.

The stream sizes follow the camera. With `--cases auto` (the default) the nominal list `NV12:1920x1080@30 NV12_Q08C:1920x1080@30` is fitted to the width, height and frame-rate range of the `qtiqmmfsrc` `video_%u` template, which the camera service fills from the cameras it found: a stream outside the range takes the largest standard size that fits, at most at the maximum rate (a 640x480 camera gets `NV12:640x480@30 NV12_Q08C:640x480@30`). The range is printed as `qtiqmmfsrc video range: ...`. An explicit size outside the range cannot link, so it ends as SKIP (FAIL with `--require 1`) with the range in the reason; a size inside it that fails is a FAIL.

The `--min-percent 95` goal is provisional. Adjust it only with device evidence for the sensor in use.

## Results

`Camera_QMMF_FPS_KPI.res` holds PASS, FAIL or SKIP. Sample logs and `kpi.tsv` are kept under `logs_Camera_QMMF_FPS_KPI/`, and the table is also printed with a `[kpi]` prefix.

- FAIL: a sample does not stream, negotiates other caps, or the median rate of a case is below the goal.
- FAIL: the device tree declares the CAMX request manager but `/dev/cam_req_mgr` is missing or the service is skipped by its start condition, the camera service is installed but cannot be started or does not listen, the `gst-inspect-1.0 qtiqmmfsrc` probe fails or hangs, the requested format is not offered by `qtiqmmfsrc`, or an option value is invalid.
- SKIP: `qtiqmmfsrc` or the camera service unit is not installed (base image), or the camera stack does not apply to the board (see Prerequisites). `--require 1` turns this into FAIL.
- SKIP: an explicit `--cases` size or rate is outside the range the camera offers (FAIL with `--require 1`).
