# IMSDK_VTransform_Flip_Validation

Functional test of the `flip-horizontal` and `flip-vertical` properties of the Qualcomm IM SDK video transform element `qtivtransform`.

## What it checks

For every mirror case (`horizontal`, `vertical`, `both`) and raw format (`RGBA`, `NV12` by default):

1. A software reference frame is made with `videoflip` (`horizontal-flip`, `vertical-flip`, `rotate-180` for both axes) and a control frame with the other axis (`none` for both axes). The two must differ by more than four times the content limit.
2. `videotestsrc ! qtivtransform flip-...=true ! video/x-raw,format=<fmt> ! videoconvert ! BGR ! filesink` runs to EOS within the timeout.
3. The `qtivtransform` source pad keeps the input size and the requested format.
4. The capture holds exactly `--frames` complete frames.
5. The first and last frames match the reference (mean absolute byte difference at most `--max-mad`) and are closer to the reference than to the control, so swapped or ignored axes fail.

## Prerequisites

- `qtivtransform` (Yocto `qcom-multimedia-image`, gst-plugins-imsdk-oss. Debian/Ubuntu `gstreamer1.0-plugins-qimsdk-oss`, installed through the package provider unless `--install 0`).
- `videotestsrc`, `videoconvert` (gst-plugins-base), `videoflip` (gst-plugins-good), `cmp` or `od`.
- No display or camera is needed.

## Run

```sh
cd Runner/suites/Multimedia/GSTreamer/IMSDK/IMSDK_VTransform_Flip_Validation
./run.sh
./run.sh --flips vertical --formats "NV12 YUY2 BGRx"
```

Options: `--flips LIST`, `--formats LIST`, `--width N`, `--height N` (multiples of 8), `--frames N`, `--pattern NAME`, `--max-mad N`, `--engine NAME`, `--timeout SEC`, `--require 0|1`, `--install 0|1`, `--out-dir DIR`.

The default `--max-mad 8` is provisional. Host measurements put interpolation differences between scalers at up to 3, a BT.601 versus BT.709 matrix mismatch at about 3.5 and a full versus limited range error at about 9.6, so 8 accepts scaler rounding and rejects a range error. Adjust it only with device evidence.

## Results

`IMSDK_VTransform_Flip_Validation.res` holds PASS, FAIL or SKIP. Pipeline logs are kept under `logs_IMSDK_VTransform_Flip_Validation/`, with the raw frames of failed cases.

- FAIL: a pipeline errors or hangs, the output size or format changes, frames are missing, or the content does not match the mirror axis, or the `gst-inspect-1.0` probe of an element hangs while loading, or installing the IMSDK packages on Debian/Ubuntu fails while the network is up.
- SKIP: `qtivtransform` or a reference element is not installed (on Debian/Ubuntu also when the IMSDK packages cannot be installed because the target has no network uplink), or the requested `--engine` is not built into this image.
