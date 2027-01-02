# Camera_QMMF_Stability

Stability test of `qtiqmmfsrc`. A multi-stream camera pipeline is started and stopped many times.

## What it checks

1. The camera service is running and listening, and the requested `--format` is in the `qtiqmmfsrc` source pad template.
2. A warm-up cycle, which must pass, then `--iterations` cycles, until `--max-seconds` is used up.
3. Every cycle must stop on EOS without errors and pass the stream checks for every stream: caps, frame count, rate within `--fps-tolerance`, gaps up to `--max-gap-ms` and full-size buffers. The cycle durations are logged with their minimum, median and maximum.
4. The camera service must still be the same process after the run (same main PID and restart count, so a crash that systemd restarted is caught) and still be listening.
5. The live dma-buf object count (debugfs `dma_buf/bufinfo`) is sampled after the warm-up and after every cycle. A steady growth of more than `--leak-tolerance` objects over the run is FAIL. Step changes caused by other users of dma-buf are not. When debugfs is not readable this check is logged as not done.
6. The kernel log of the run must have no oops, BUG or warning in the CAMX camera drivers (`cam_*`) or the dma-buf code. Faults of other drivers are logged as warnings.

## Prerequisites

- Config 2/overlay image. `qtiqmmfsrc` comes from gst-plugins-imsdk-prop built with the `camera` PACKAGECONFIG, which needs camera-service. The base image has neither, so the result there is SKIP.
- The camera service unit (`qti-cam-server.service`, or `cam-server.service`). It is started when it is inactive and stopped again afterwards, provided the CAMX request manager device `/dev/cam_req_mgr` exists. Without that device, or when systemd skips the unit by its start condition (no video node bound to a camera driver), the result is SKIP when the device tree declares no enabled `qcom,cam-req-mgr` node (the board has no CAMX camera), and FAIL when it declares one (the CAMX kernel module did not load or bind). Its socket (`--server-socket`, default `/run/cam_server/le_cam_socket`) must listen within `--server-wait` seconds.
- A camera sensor connected to the selected camera id.
- `queue`, `identity` and `fakesink` (GStreamer core elements).
- Debian/Ubuntu: missing IMSDK packages are installed through the package provider unless `--install 0`.
- Root and a mounted debugfs for the dma-buf check.

## Run

```sh
cd Runner/suites/Multimedia/GSTreamer/Camera/Camera_QMMF_Stability
./run.sh
./run.sh --iterations 100 --max-seconds 3600
```

Options: `--camera ID`, `--format NV12|NV12_Q08C`, `--streams auto|"WxH@FPS ..."` (1 to 4), `--iterations N`, `--duration SEC`, `--max-seconds N`, `--leak-tolerance N`, `--fps-tolerance PCT`, `--max-gap-ms MS`, `--server-socket PATH`, `--server-wait SEC`, `--require 0|1`, `--install 0|1`, `--out-dir DIR`.

The stream sizes follow the camera. With `--streams auto` (the default) the nominal list `1280x720@30 640x480@30` is fitted to the width, height and frame-rate range of the `qtiqmmfsrc` `video_%u` template, which the camera service fills from the cameras it found: a stream outside the range takes the largest standard size that fits, at most at the maximum rate, and streams of one camera keep different sizes (a 640x480 camera gets `640x480@30 320x240@30`). The range is printed as `qtiqmmfsrc video range: ...`. An explicit size outside the range cannot link, so it ends as SKIP (FAIL with `--require 1`) with the range in the reason; a size inside it that fails is a FAIL.

The `--fps-tolerance 10` and `--max-gap-ms 1000` defaults are provisional. They accept the frame-rate settling of the first seconds and reject a stream that runs at a different rate or stalls. Adjust them only with device evidence. The `--leak-tolerance 16` default is provisional too.

## Results

`Camera_QMMF_Stability.res` holds PASS, FAIL or SKIP. Cycle logs, `cycle_ms.txt` and `dmabuf_series.txt` are kept under `logs_Camera_QMMF_Stability/`.

- FAIL: the warm-up or a cycle fails a stream check, the camera service restarts or stops listening, the dma-buf count grows steadily, or a camera driver or dma-buf kernel fault is logged.
- FAIL: the device tree declares the CAMX request manager but `/dev/cam_req_mgr` is missing or the service is skipped by its start condition, the camera service is installed but cannot be started or does not listen, the `gst-inspect-1.0 qtiqmmfsrc` probe fails or hangs, the requested format is not offered by `qtiqmmfsrc`, or an option value is invalid.
- SKIP: `qtiqmmfsrc` or the camera service unit is not installed (base image), or the camera stack does not apply to the board (see Prerequisites). `--require 1` turns this into FAIL.
- SKIP: an explicit `--streams` size or rate is outside the range the camera offers (FAIL with `--require 1`).
