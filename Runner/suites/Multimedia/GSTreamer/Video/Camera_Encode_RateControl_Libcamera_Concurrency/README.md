# Camera_Encode_RateControl_Libcamera_Concurrency

Concurrency suite for camera-sourced H.264/H.265 rate control (PRD PR77440). Runs on the base and overlay images; needs a
libcamera camera, `libcamerasrc` and the V4L2 encoder elements. Helpers live in
`Runner/utils/lib_camera_ratecontrol.sh`.

Runs the first case solo, then again while `--decode-clients` (`LCR_DECODE_CLIENTS`, default 1) parallel clients loop hardware decode of a clip the suite encodes first. The solo run is a reference only: its fps and bitrate are logged next to the concurrent run, and the verdict applies the same absolute thresholds to both (no relative drop is asserted until board data gives a basis). Both encodes must pass, every decode client must complete at least one run and every run must exit 0.

## Parameters

| Option | YAML param | Default | Meaning |
|---|---|---|---|
| `--cases` | `LCR_CASES` | h264 CBR VGA 1 Mbps high, h264 VBR 720p 3 Mbps high, h265 CBR 720p 3 Mbps main, h265 VBR 1080p 6 Mbps main | `codec:mode:res:bitrate[:profile]`, blank or comma separated. res is `vga`, `720p`, `1080p`, `uhd` or `WxH` |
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

`gst-launch-1.0` or `gst-inspect-1.0` missing (not a multimedia image), no camera per the device
tree (no enabled CAMSS node, or no enabled sensor linked to CAMSS through `remote-endpoint`), a
linked sensor that gave no I2C ACK at probe (`-ENXIO`/`-EREMOTEIO` in the kernel log: the module is
not fitted on that unit), the encoder element missing, the size not negotiated by the camera in a 4 s probe, MBR
not in the encoder `video_bitrate_mode` menu (MBR rows, which are selectable and not in the default cases because the iris encoder menu has VBR, CBR and CQ but no MBR; the menu is printed). `libcamerasrc` or `cam`
missing is a SKIP only off qcom-distro; on a qcom-distro image that has GStreamer it is a FAIL (see
below). When `cam -l` lists no camera although the DT links an enabled sensor to CAMSS, the suite
FAILs: the board declares a camera that did not come up. A `gst-inspect-1.0 libcamerasrc` or `cam -l`
that does not return within 60 s also FAILs, with its output and the media kernel lines. The console prints the DT CAMSS nodes and
sensor graph, `cam -l`, the media-ctl entities and the camss/sensor kernel lines. A present camera or
encoder that misbehaves FAILs.

## Image applicability

| Image | Packaging (meta-qcom-distro `recipes-products/images`) | Expected verdict |
|---|---|---|
| base, `qcom-multimedia-image` | `gstreamer1.0`, `gstreamer1.0-plugins-good` (v4l2h264enc/v4l2h265enc), `libcamera` (`cam`, built with `-Dcam=enabled`), `libcamera-gst` (`libcamerasrc`, `PACKAGECONFIG:append:qcom-distro = " gst"` in `recipes-multimedia/libcamera/libcamera_%.bbappend`): `qcom-multimedia-image.bb` lines 14-20; `media-ctl`, `v4l-utils`: `packagegroup-qcom-test-pkgs.bb` | runs; SKIP only when the device tree links no enabled sensor to CAMSS, FAIL when it links one and `cam -l` lists no camera |
| overlay, `qcom-multimedia-proprietary-image` | `require qcom-multimedia-image.bb` (line 1), so the same packages; adds `iris-video-dlkm` (line 20), the encoder is the downstream video driver, and `camx-*`/`camera-service`, which this suite does not use | runs; same rule |
| debug, RT | the same image recipes; meta-qcom `ci/debug.yml` and `ci/linux-qcom-rt-6.18.yml` change only `local.conf` and the kernel | as base/overlay |

Absent by design (no GStreamer: console or minimal image) is a SKIP. Shipped but missing (`libcamerasrc`
or `cam` absent on a qcom-distro image with GStreamer) is a FAIL that names the package.
