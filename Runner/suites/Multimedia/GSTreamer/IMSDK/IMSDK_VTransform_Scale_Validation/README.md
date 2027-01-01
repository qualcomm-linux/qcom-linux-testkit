# IMSDK_VTransform_Scale_Validation

Functional test of scaling with the Qualcomm IM SDK video transform element `qtivtransform`. The output size is set by the downstream caps.

## What it checks

For every output size (`160x128` down, `640x512` up, `480x192` with another aspect ratio by default) and raw format (`RGBA`, `NV12`):

1. A reference frame is scaled with `videoscale`, and a control frame is the mirrored image scaled the same way. The two must differ by more than four times the content limit.
2. `videotestsrc ! qtivtransform ! video/x-raw,format=<fmt>,width=<w>,height=<h> ! videoconvert ! BGR ! filesink` runs to EOS within the timeout.
3. The `qtivtransform` source pad negotiates the requested size and format.
4. The capture holds exactly `--frames` complete frames.
5. The first and last frames match the reference (mean absolute byte difference at most `--max-mad`) and are closer to it than to the control.

Different interpolation filters (nearest, bilinear, 4-tap, Lanczos) differ by less than 3 on this pattern, so the default limit of 8 accepts any of them while a wrong or stale image fails.

## Prerequisites

- `qtivtransform` (Yocto `qcom-multimedia-image`, gst-plugins-imsdk-oss. Debian/Ubuntu `gstreamer1.0-plugins-qimsdk-oss`, installed through the package provider unless `--install 0`).
- `videotestsrc`, `videoconvert`, `videoscale` (gst-plugins-base), `videoflip` (gst-plugins-good), `cmp` or `od`.
- No display or camera is needed.

## Run

```sh
cd Runner/suites/Multimedia/GSTreamer/IMSDK/IMSDK_VTransform_Scale_Validation
./run.sh
./run.sh --sizes "1920x1080 640x360" --width 3840 --height 2160 --formats NV12
```

Options: `--sizes LIST`, `--formats LIST`, `--width N`, `--height N` (multiples of 8), `--frames N`, `--pattern NAME`, `--max-mad N`, `--engine NAME`, `--timeout SEC`, `--require 0|1`, `--install 0|1`, `--out-dir DIR`. A size equal to the input is rejected as FAIL, qtivtransform would pass the frames through without scaling them.

The default `--max-mad 8` is provisional. Host measurements put interpolation differences between scalers at up to 3, a BT.601 versus BT.709 matrix mismatch at about 3.5 and a full versus limited range error at about 9.6, so 8 accepts scaler rounding and rejects a range error. Adjust it only with device evidence.

## Results

`IMSDK_VTransform_Scale_Validation.res` holds PASS, FAIL or SKIP. Pipeline logs are kept under `logs_IMSDK_VTransform_Scale_Validation/`, with the raw frames of failed cases.

- FAIL: a pipeline errors or hangs, the output size or format is wrong, frames are missing, or the content does not match the scaled reference, or the `gst-inspect-1.0` probe of an element hangs while loading, or installing the IMSDK packages on Debian/Ubuntu fails while the network is up.
- SKIP: `qtivtransform` or a reference element is not installed (on Debian/Ubuntu also when the IMSDK packages cannot be installed because the target has no network uplink), or the requested `--engine` is not built into this image.
