# Video_V4L2_Encode_Rotate_Flip_Dynamic_Validation

Verify a dynamic HFlip or VFlip control applied at a frame number takes effect from that frame in the decoded output of the V4L2 encoder. Base and overlay builds.

Needs the V4L2 encoder with ROTATE, HFLIP and VFLIP controls (qcom iris driver, V4L2_CID_ROTATE/HFLIP/VFLIP via iris_set_rotation and iris_set_flip), `iris_v4l2_test` and python3. The decoded pixels are checked with FFmpeg when it is installed, otherwise with `iris_v4l2_test` on the hardware decoder; the log names the decoder used.

SKIP conditions: no `iris_v4l2_test`; no `/dev/video` encoder node answering VIDIOC_QUERYCTRL for the three controls while the bound codec driver (or no enabled `video-codec` device) is named on the console; a codec node refused with EBUSY while another process holds a codec node (the console names the holders); the tool rejecting the control names. FAIL: an enabled `video-codec` platform device with no driver bound (the console names the reason: deferred supplier, probe failure, driver not bound, no driver), or a node of the bound codec that cannot be opened for another reason (EACCES/EPERM, EBUSY with no holder, or a firmware/core init failure at the first open), each with the codec inventory and kernel lines; encode error, wrong SPS size, wrong frame count, PSNR below the goal, decode error, kernel faults for iris/venus/vidc/v4l2/vb2, or a codec core or firmware fault line (firmware watchdog, firmware system error or Err_Fatal, core force deinit, dropped sessions) in the case window.

Direction of a 90 or 270 turn is not fixed by the V4L2 control description, so the pixel check accepts a clockwise or counter-clockwise turn (and either flip/rotate order) and the functional suite requires 90 and 270 to be opposite. The pixel check compares luma only. Control names default to `Rotate`, `HFlip`, `VFlip` and can be set with the environment variables `VRF_NAME_ROTATE`, `VRF_NAME_HFLIP`, `VRF_NAME_VFLIP`. The dynamic suite writes `{"Id": ..., "Value": 1, "Fnum": N}` in `DynamicControls`; a tool that rejects it gives SKIP.

Build: base and overlay images. Logs: `results/Video_V4L2_Encode_Rotate_Flip_Dynamic_Validation/run-*`; result: `Video_V4L2_Encode_Rotate_Flip_Dynamic_Validation.res` in the working directory.

## Standalone usage

```sh
cd Runner/suites/Multimedia/Video/Video_V4L2_Encode_Rotate_Flip_Dynamic_Validation
./run.sh --help
./run.sh --app /usr/bin/iris_v4l2_test
```

| Option | Default | YAML param |
| --- | --- | --- |
| `--app` | installed | `APP` |
| `--app-dir` | unset | `APP_FALLBACK_DIR` |
| `--codecs` | `avc hevc` | `CODECS` (avc hevc) |
| `--resolutions` | `1280x720` | `RESOLUTIONS` (WxH list) |
| `--frames` | `24` | `FRAMES` (frames per encode) |
| `--flip-frame` | `10` | `FLIP_FRAME` (frame the flip is applied at) |
| `--settle` | `4` | `SETTLE` (frames allowed for the firmware to apply it) |
| `--timeout` | `180` | `TIMEOUT` (per-encode deadline in seconds) |

## Known limits

- Every frame must reach `--min-psnr`: frames before the flip frame against the unflipped input, later frames against the better of flipped and unflipped.

## Image applicability

The codec driver this suite drives depends on the image, from meta-qcom packaging:

| Image | Packaging | V4L2 codec driver |
| --- | --- | --- |
| base, `qcom-multimedia-image` | meta-qcom-distro `recipes-products/images/qcom-multimedia-image.bb` (`require qcom-console-image.bb`), no video module package | in-kernel `qcom-iris` (linux-qcom), also on qrb2210 (`qcm2290_data`, AR50LT, whose encoder tables have no rotate/flip controls) |
| overlay, `qcom-multimedia-proprietary-image` | `qcom-multimedia-proprietary-image.bb` (`require qcom-multimedia-image.bb`, `CORE_IMAGE_BASE_INSTALL += iris-video-dlkm`), meta-qcom `recipes-kernel/iris-video-module/iris-video-dlkm_1.0.29.bb` | out-of-tree `iris_vidc` on qcm6490, qcs9100, qcs8300 and glymur (`ALTERNATIVE_PRIORITY_${PN}-bl-vidc:<machine> = "50"` blacklists the in-kernel driver), in-kernel `qcom-iris` on every other machine (`-bl-vidc` priority 150) |

Both images ship a codec driver, so the suite applies to both, and LAVA runs it on `image_type=both`. Neither image packages `iris_v4l2_test` (qualcomm-linux/meta-qcom#1308), so the lab stages it. The debug and RT images are not part of the multimedia validation matrix.
