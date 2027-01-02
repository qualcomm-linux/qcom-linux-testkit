# Camera_QMMF_MultiStream_Validation

Functional test of multi-stream capture with the Qualcomm IM SDK camera source `qtiqmmfsrc`. One element delivers several video streams with different sizes and frame rates from one camera at the same time.

## What it checks

1. The camera service is running and listening, and the requested `--format` (NV12, or NV12_Q08C for UBWC) is in the `qtiqmmfsrc` source pad template.
2. Baseline: the first stream alone, to separate a camera that does not stream at all from a multi-stream failure.
3. All `--streams` run from one `qtiqmmfsrc` through its `video_%u` request pads, each ending in an `identity` and `fakesink`.
4. For every stream, from the buffer timestamps after a 3 s start-up allowance:
   - the negotiated caps match the requested width, height, format and frame rate,
   - at least half of the expected frames arrive,
   - the measured rate is within `--fps-tolerance` percent of the requested rate,
   - no gap between frames is longer than `--max-gap-ms`,
   - every NV12 buffer holds at least width x height x 3/2 bytes.
5. The pipeline must stop on EOS when interrupted after `--duration` seconds, without errors.

## Prerequisites

- Config 2/overlay image. `qtiqmmfsrc` comes from gst-plugins-imsdk-prop built with the `camera` PACKAGECONFIG, which needs camera-service. The base image has neither, so the result there is SKIP.
- The camera service unit (`qti-cam-server.service`, or `cam-server.service`). It is started when it is inactive and stopped again afterwards, provided the CAMX request manager device `/dev/cam_req_mgr` exists. Without that device, or when systemd skips the unit by its start condition (no video node bound to a camera driver), the result is SKIP when the device tree declares no enabled `qcom,cam-req-mgr` node (the board has no CAMX camera), and FAIL when it declares one (the CAMX kernel module did not load or bind). Its socket (`--server-socket`, default `/run/cam_server/le_cam_socket`) must listen within `--server-wait` seconds.
- A camera sensor connected to the selected camera id.
- `queue`, `identity` and `fakesink` (GStreamer core elements).
- Debian/Ubuntu: missing IMSDK packages are installed through the package provider unless `--install 0`.

## Run

```sh
cd Runner/suites/Multimedia/GSTreamer/Camera/Camera_QMMF_MultiStream_Validation
./run.sh
./run.sh --format NV12_Q08C --streams "1920x1080@30 1280x720@30 640x480@15"
```

Options: `--camera ID`, `--format NV12|NV12_Q08C`, `--streams auto|"WxH@FPS ..."` (2 to 4), `--duration SEC`, `--fps-tolerance PCT`, `--max-gap-ms MS`, `--server-socket PATH`, `--server-wait SEC`, `--require 0|1`, `--install 0|1`, `--out-dir DIR`.

The stream sizes follow the camera. With `--streams auto` (the default) the nominal list `1920x1080@30 1280x720@15` is fitted to the width, height and frame-rate range of the `qtiqmmfsrc` `video_%u` template, which the camera service fills from the cameras it found: a stream outside the range takes the largest standard size that fits, at most at the maximum rate, and streams of one camera keep different sizes (a 640x480 camera gets `640x480@30 320x240@15`). The range is printed as `qtiqmmfsrc video range: ...`. An explicit size outside the range cannot link, so it ends as SKIP (FAIL with `--require 1`) with the range in the reason; a size inside it that fails is a FAIL.

The `--fps-tolerance 10` and `--max-gap-ms 1000` defaults are provisional. They accept the frame-rate settling of the first seconds and reject a stream that runs at a different rate or stalls. Adjust them only with device evidence.

## Results

`Camera_QMMF_MultiStream_Validation.res` holds PASS, FAIL or SKIP. Pipeline logs are kept under `logs_Camera_QMMF_MultiStream_Validation/`.

- FAIL: the baseline or the multi-stream pipeline does not stream, logs an error, does not stop on EOS, or a stream has the wrong caps, too few frames, the wrong rate, a long gap or short buffers.
- FAIL: the device tree declares the CAMX request manager but `/dev/cam_req_mgr` is missing or the service is skipped by its start condition, the camera service is installed but cannot be started or does not listen, the `gst-inspect-1.0 qtiqmmfsrc` probe fails or hangs, the requested format is not offered by `qtiqmmfsrc`, or an option value is invalid.
- SKIP: `qtiqmmfsrc` or the camera service unit is not installed (base image), or the camera stack does not apply to the board (see Prerequisites). `--require 1` turns this into FAIL.
- SKIP: an explicit `--streams` size or rate is outside the range the camera offers (FAIL with `--require 1`).
