# Video_V4L2_Encode_Rotate_Flip_Concurrency

Run as many V4L2 encoder sessions at once as the driver holds (detected on the DUT) with different rotation and flip settings, one unrotated, and verify each output. Base and overlay builds.

Needs the V4L2 encoder with ROTATE, HFLIP and VFLIP controls (qcom iris driver, V4L2_CID_ROTATE/HFLIP/VFLIP via iris_set_rotation and iris_set_flip), `iris_v4l2_test` and python3. The decoded pixels are checked with FFmpeg when it is installed, otherwise with `iris_v4l2_test` on the hardware decoder; the log names the decoder used.

SKIP conditions: no `iris_v4l2_test`; no `/dev/video` encoder node answering VIDIOC_QUERYCTRL for the three controls while the bound codec driver (or no enabled `video-codec` device) is named on the console; a codec node refused with EBUSY while another process holds a codec node (the console names the holders); the tool rejecting the control names. FAIL: an enabled `video-codec` platform device with no driver bound (the console names the reason: deferred supplier, probe failure, driver not bound, no driver), or a node of the bound codec that cannot be opened for another reason (EACCES/EPERM, EBUSY with no holder, or a firmware/core init failure at the first open), each with the codec inventory and kernel lines; encode error, wrong SPS size, wrong frame count, PSNR below the goal, decode error, kernel faults for iris/venus/vidc/v4l2/vb2, or a codec core or firmware fault line (firmware watchdog, firmware system error or Err_Fatal, core force deinit, dropped sessions) in the case window.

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
| `--workers` | `auto` | `WORKERS` (`null` = detected, see Session count; N = 2..64 override) |
| `--mix` | `0:0:0 90:0:0 180:1:0 270:0:1` | `MIX` (rotate:hflip:vflip per worker, round robin) |
| `--min-psnr` | `25` | `MIN_PSNR` (luma PSNR goal in dB) |
| `--timeout` | `300` | `TIMEOUT` (per-encode deadline in seconds) |

## Session count (detected on the DUT)

The number of overlapping sessions is a DUT capacity, so it is not fixed in the
suite. With `--workers auto` (the default; YAML `WORKERS: null`):

1. The instance capacity of the encoder node is detected once: the node is opened
   again and again with no format and no buffers until the driver refuses an open
   (`video_m2m_open_cap` in `Runner/utils/lib_video.sh`; the in-kernel iris driver
   refuses beyond `max_session_count` times the core count). A generic safety bound
   (64, or the open-file limit minus 32) stops the probe on a driver without an
   instance limit and is logged as such.
2. For each codec and resolution, `video_rf_client.py sessions` holds up to that many
   sessions configured like the encode (`S_FMT` on both queues, the `OUTPUT` crop set
   to the frame size with `S_SELECTION`, 32 buffers per queue with `REQBUFS`,
   `STREAMON` on both queues) until the driver refuses one for load: `ENOMEM` or `ENOSPC` at
   `REQBUFS` or `STREAMON` (the in-kernel iris driver sums the core load in
   `queue_setup` and again at `STREAMON` and returns `ENOMEM` over it). The held count
   is the worker count of that cell; that refusal at the limit is the expected result.
   Any other errno (`EINVAL` of a failed firmware session open, `ETIMEDOUT`, `EIO`,
   `EBUSY` of an errored instance), a refused open below the instance capacity, or a
   load refusal of the first session is a failure below capacity: the cell FAILs with
   the probe line and the codec kernel lines since the probe started (all of them up
   to 40, else the first 15 and the last 25, after every codec core or firmware fault
   line), and the FAIL names the first fault line, else the first codec kernel error
   line.

The probe prints each held session as it goes (`SESSCAP-HELD n=...`). After it closes its sessions,
the workers start only once the node accepts N opens again (`video_m2m_wait_open_cap`, up to 15 s),
because a driver can count a started session until its firmware close completes. Still fewer after
15 s is a FAIL naming the accepted count.

The console prints `[config] <codec>_<WxH> workers=N source=...` with the probe line.
All N encodes then overlap and every one must succeed; their pixel checks (decode and
PSNR) run after the last encode ended, so the overlapping workers hold only encoder
sessions. A cell with fewer than two sessions to overlap (an instance capacity of 1,
or a driver that holds one configured session of that size) gives SKIP with the probe
evidence. A cell counts as a concurrency result only when at least two of its
overlapping encodes were judged (not SKIP). The sequential rotate=90 pin encodes are
evidence only: a run with no such cell ends SKIP (or FAIL when something failed),
never PASS. `--workers N` overrides the detection.

## Known limits

- The rotate direction and flip order are learned on the first rotated case and then checked for consistency only; the direction the iris firmware implements is not asserted (open gap).
- Descriptor, memory and slab figures describe the run.sh shell and system-wide counters, they are reported and not a driver leak gate; use the debug build kmemleak for that.

## Image applicability

The codec driver this suite drives depends on the image, from meta-qcom packaging:

| Image | Packaging | V4L2 codec driver |
| --- | --- | --- |
| base, `qcom-multimedia-image` | meta-qcom-distro `recipes-products/images/qcom-multimedia-image.bb` (`require qcom-console-image.bb`), no video module package | in-kernel `qcom-iris` (linux-qcom), also on qrb2210 (`qcm2290_data`, AR50LT, whose encoder tables have no rotate/flip controls) |
| overlay, `qcom-multimedia-proprietary-image` | `qcom-multimedia-proprietary-image.bb` (`require qcom-multimedia-image.bb`, `CORE_IMAGE_BASE_INSTALL += iris-video-dlkm`), meta-qcom `recipes-kernel/iris-video-module/iris-video-dlkm_1.0.29.bb` | out-of-tree `iris_vidc` on qcm6490, qcs9100, qcs8300 and glymur (`ALTERNATIVE_PRIORITY_${PN}-bl-vidc:<machine> = "50"` blacklists the in-kernel driver), in-kernel `qcom-iris` on every other machine (`-bl-vidc` priority 150) |

Both images ship a codec driver, so the suite applies to both, and LAVA runs it on `image_type=both`. Neither image packages `iris_v4l2_test` (qualcomm-linux/meta-qcom#1308), so the lab stages it. The debug and RT images are not part of the multimedia validation matrix.
