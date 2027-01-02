# Camera_Encode_RateControl_QMMF_KPI

Measurement suite. Threshold misses are measurements (not FAIL); invalid runs (pipeline error, no frames, wrong profile or size, kernel fault) FAIL. `MIN_FPS_PCT` and `MAX_BR_DEV_PCT` are optional goals, never defaulted.

Level: kpi. Build: Config 2/overlay image only (CAMX camera stack, qtiqmmfsrc, v4l2h264enc/v4l2h265enc).
Component: qtiqmmfsrc (qcom-gstreamer / CAMX) and the iris/venus encoder (V4L2 BITRATE, BITRATE_MODE, BITRATE_PEAK controls).

## How it judges
- Camera: identity `last-message` lines give each camera buffer's timestamp. Delivered fps >= 95% of requested; no timestamp step above 2 frame periods after 5 warm-up frames; no backward timestamps.
- Encoder: frames >= 95% of camera frames; average bitrate <= target + 30% (CBR also >= target - 50%); parser caps profile equals the requested one; size equals the request; gst-discoverer confirms codec, size and duration when present.
- Kernel: only fault blocks naming camera/codec paths in the run window FAIL (`kernel_log_filter_faults`).
- The default thresholds are initial values to be confirmed by LAVA runs; they are parameters (see `--help`).

## SKIP conditions
qtiqmmfsrc missing; no frames from camera `CAMERA_ID` at NV12 1280x720@30 (fitted to the camera range) and the booted device tree declares no CAMX camera (no enabled `qcom,cam-req-mgr` node and no `/dev/cam_req_mgr`; or the tree is unreadable). Upstream CAMSS sensor nodes and `/reserved-memory` camera carve-outs do not count: camx-dlkm binds only to `qcom,cam-req-mgr`, which only the `*-camx` DT overlays declare, and UEFI boots those only when the unit's `VendorDtbOverlays` lists `camx`. With the CAMX camera declared and no frames the suite prints the camera sensor probe lines of the boot (`Probe success for` / `Probe failed for`, CCI errors, `read id`, regulator and power lines) and the camera service journal. It SKIPs as hardware absent only when no probe succeeded, every failed probe carries a `slave_addr` and is paired with a CCI `ERROR with Slave <addr>` logged inside that same probe (after the previous probe result line, so a NACK of one sensor never covers another sensor at the same address on a different CCI master) and no camera regulator or power failure was logged; it prints each probed sensor, its address and the line that decided it. Any other no-frames case FAILs (an address that answered with a wrong id, a power failure, a sensor that probed but gives no frames). A case whose format, size or frame rate the qtiqmmfsrc `video_%u` template does not advertise SKIPs naming the range; an advertised stream that gives no frames FAILs; when the range was not read, a stream that gives no frames SKIPs and says the range is unknown. The encoder does not accept the profile at that size. A present but misbehaving camera or encoder FAILs.

## Camera range
qtiqmmfsrc accepts only the width, height and frame rate range of its `video_%u` pad template, which the camera service builds from the cameras it enumerated. The suite reads and prints that range (`gst-inspect-1.0 qtiqmmfsrc`) and the camera service `RAW range` / `Max FPS` journal lines. With `FIT_RANGE=auto` (default) a stream outside the range runs at the largest standard size no larger than requested that fits, at the frame rate capped to the camera maximum, with the bitrate scaled by the pixel-rate ratio (at least 64000 bit/s); the console prints the fitted case. With `FIT_RANGE=explicit` such a stream SKIPs naming the range.

## Standalone usage
```
cd Runner/suites/Multimedia/GSTreamer/Video/Camera_Encode_RateControl_QMMF_KPI
./run.sh --help
./run.sh [options]
cat Camera_Encode_RateControl_QMMF_KPI.res
```
Same defaults as the YAML. Evidence (logs, csv) goes to `./results`; the console shows every measurement.

## Parameters
  SAMPLES: "5"
  WARMUPS: "1"
  CASE: "h264:cbr:1080p:30:high:8000000:nv12"
  DURATION: "10"
  MIN_FPS_PCT: ""
  MAX_BR_DEV_PCT: ""
  FIT_RANGE: "auto"

## Later-run refusals
A case the camera or encoder refuses on the first run SKIPs (not offered); a refusal on a later run, after valid runs of the same case, FAILs as the camera or encoder having stopped being usable.
