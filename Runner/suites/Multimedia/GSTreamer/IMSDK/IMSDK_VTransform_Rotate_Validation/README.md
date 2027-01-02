# IMSDK_VTransform_Rotate_Validation

Functional test of the `rotate` property of the Qualcomm IM SDK video transform element `qtivtransform`.

## What it checks

For every rotation (`90CW`, `90CCW`, `180`) and raw format (`RGBA`, `NV12` by default):

1. A software reference frame is made with `videoflip` (`clockwise`, `counterclockwise`, `rotate-180`) and a control frame with the opposite rotation (`none` for 180). The two must differ by more than four times the content limit, so the pattern can tell the rotations apart.
2. `videotestsrc ! qtivtransform rotate=<r> ! video/x-raw,format=<fmt> ! videoconvert ! BGR ! filesink` runs to EOS within the timeout.
3. The `qtivtransform` source pad negotiates the rotated size (width and height swapped for 90 degrees) in the requested format.
4. The capture holds exactly `--frames` complete frames.
5. The first and last frames match the reference (mean absolute byte difference at most `--max-mad`) and are closer to the reference than to the control.

The pattern `smpte-rp-219` is static and asymmetric in both axes. All frames are converted to packed BGR by `videoconvert`, so the comparison does not depend on the stride or alignment of the transform output.

## Prerequisites

- `qtivtransform` (Yocto `qcom-multimedia-image`, gst-plugins-imsdk-oss. Debian/Ubuntu `gstreamer1.0-plugins-qimsdk-oss`, installed through the package provider unless `--install 0`).
- `videotestsrc`, `videoconvert` (gst-plugins-base), `videoflip` (gst-plugins-good), `cmp` or `od`.
- No display or camera is needed.

## Run

```sh
cd Runner/suites/Multimedia/GSTreamer/IMSDK/IMSDK_VTransform_Rotate_Validation
./run.sh
./run.sh --rotations 180 --formats "NV12 I420 YUY2" --width 1920 --height 1080
./run.sh --engine gles
```

Options: `--rotations LIST`, `--formats LIST`, `--width N`, `--height N` (multiples of 8), `--frames N`, `--pattern NAME`, `--max-mad N`, `--engine NAME`, `--timeout SEC`, `--require 0|1`, `--install 0|1`, `--out-dir DIR`.

The default `--max-mad 8` is provisional. Host measurements put interpolation differences between scalers at up to 3, a BT.601 versus BT.709 matrix mismatch at about 3.5 and a full versus limited range error at about 9.6, so 8 accepts scaler rounding and rejects a range error. Adjust it only with device evidence.

## Results

`IMSDK_VTransform_Rotate_Validation.res` holds PASS, FAIL or SKIP. Pipeline logs are kept under `logs_IMSDK_VTransform_Rotate_Validation/`. The raw frames of a failed case are kept next to its log for inspection.

- FAIL: a pipeline errors or hangs, the output size or format is wrong, frames are missing, or the content does not match the rotation, or the `gst-inspect-1.0` probe of an element hangs while loading, or installing the IMSDK packages on Debian/Ubuntu fails while the network is up.
- SKIP: `qtivtransform` or a reference element is not installed (on Debian/Ubuntu also when the IMSDK packages cannot be installed because the target has no network uplink), or the requested `--engine` is not built into this image.
