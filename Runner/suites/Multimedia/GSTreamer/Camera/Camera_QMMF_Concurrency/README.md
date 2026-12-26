# Camera_QMMF_Concurrency

Concurrency test of the camera service. Several clients, each a separate `gst-launch-1.0` process with its own `qtiqmmfsrc` element and stream, run at the same time. Clients on the same camera id test multi-client sharing of one camera, clients on different ids test several cameras at once.

## What it checks

1. The camera service is running and listening, and the requested `--format` is in the `qtiqmmfsrc` source pad template.
2. Baseline: the first client alone.
3. All `--clients` start together. The client processes must run together for at least half of `--duration`, measured from their start and end times. Otherwise the result is SKIP with the timing, unless a client already failed.
4. Every client must stop on EOS without errors and pass the same stream checks as the multi-stream test: caps, frame count, rate within `--fps-tolerance`, gaps up to `--max-gap-ms` and full-size buffers.
5. The camera service must still be the same process after the run (same main PID and restart count, so a crash that systemd restarted is caught) and still be listening.

## Prerequisites

- Config 2/overlay image. `qtiqmmfsrc` comes from gst-plugins-imsdk-prop built with the `camera` PACKAGECONFIG, which needs camera-service. The base image has neither, so the result there is SKIP.
- The camera service unit (`qti-cam-server.service`, or `cam-server.service`). It is started when it is inactive and stopped again afterwards, provided the CAMX request manager device `/dev/cam_req_mgr` exists. Without that device, or when systemd skips the unit by its start condition (no video node bound to a camera driver), the result is SKIP when the device tree declares no enabled `qcom,cam-req-mgr` node (the board has no CAMX camera), and FAIL when it declares one (the CAMX kernel module did not load or bind). Its socket (`--server-socket`, default `/run/cam_server/le_cam_socket`) must listen within `--server-wait` seconds.
- A camera sensor connected to the selected camera id.
- `queue`, `identity` and `fakesink` (GStreamer core elements).
- Debian/Ubuntu: missing IMSDK packages are installed through the package provider unless `--install 0`.

## Run

```sh
cd Runner/suites/Multimedia/GSTreamer/Camera/Camera_QMMF_Concurrency
./run.sh
./run.sh --clients "0:1920x1080@30 1:1920x1080@30"
```

Options: `--clients auto|"CAM:WxH@FPS ..."` (2 to 4), `--format NV12|NV12_Q08C`, `--duration SEC`, `--fps-tolerance PCT`, `--max-gap-ms MS`, `--server-socket PATH`, `--server-wait SEC`, `--require 0|1`, `--install 0|1`, `--out-dir DIR`.

The stream sizes follow the camera. With `--clients auto` (the default) the nominal list `0:1280x720@30 0:640x480@30` is fitted to the width, height and frame-rate range of the `qtiqmmfsrc` `video_%u` template, which the camera service fills from the cameras it found: a stream outside the range takes the largest standard size that fits, at most at the maximum rate, and streams of one camera keep different sizes (a 640x480 camera gets `0:640x480@30 0:320x240@30`). The range is printed as `qtiqmmfsrc video range: ...`. An explicit size outside the range cannot link, so it ends as SKIP (FAIL with `--require 1`) with the range in the reason; a size inside it that fails is a FAIL.

The `--fps-tolerance 10` and `--max-gap-ms 1000` defaults are provisional. They accept the frame-rate settling of the first seconds and reject a stream that runs at a different rate or stalls. Adjust them only with device evidence.

## Results

`Camera_QMMF_Concurrency.res` holds PASS, FAIL or SKIP. Client logs are kept under `logs_Camera_QMMF_Concurrency/`.

- FAIL: the baseline client does not stream, a client fails or misses a stream check while the others run, or the camera service restarts or stops listening.
- FAIL: the device tree declares the CAMX request manager but `/dev/cam_req_mgr` is missing or the service is skipped by its start condition, the camera service is installed but cannot be started or does not listen, the `gst-inspect-1.0 qtiqmmfsrc` probe fails or hangs, the requested format is not offered by `qtiqmmfsrc`, or an option value is invalid.
- SKIP: `qtiqmmfsrc` or the camera service unit is not installed (base image), or the camera stack does not apply to the board (see Prerequisites). `--require 1` turns this into FAIL.
- SKIP: the clients did not run together long enough (slow start-up), increase `--duration`.
- SKIP: an explicit `--clients` size or rate is outside the range the camera offers (FAIL with `--require 1`).
