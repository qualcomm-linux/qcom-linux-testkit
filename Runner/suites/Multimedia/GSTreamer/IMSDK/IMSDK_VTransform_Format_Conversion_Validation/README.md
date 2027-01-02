# IMSDK_VTransform_Format_Conversion_Validation

Functional test of raw color format conversion with the Qualcomm IM SDK video transform element `qtivtransform`.

## What it checks

For every `IN:OUT` pair (`NV12:RGBA RGBA:NV12 NV12:BGR YUY2:NV12 I420:RGBA RGBA:GRAY8` by default):

1. A reference frame is converted with `videoconvert`, and a control frame is the mirrored image converted the same way. The two must differ by more than four times the content limit.
2. `videotestsrc ! video/x-raw,format=<IN> ! qtivtransform ! video/x-raw,format=<OUT> ! videoconvert ! BGR ! filesink` runs to EOS within the timeout.
3. The `qtivtransform` source pad negotiates the output format at the input size.
4. The capture holds exactly `--frames` complete frames.
5. The first and last frames match the reference (mean absolute byte difference at most `--max-mad`) and are closer to it than to the control.

A BT.601 against BT.709 matrix difference costs about 3.5 on this pattern and passes the default limit of 8. A full against limited range error (about 9.6) or swapped channels fail.

## Prerequisites

- `qtivtransform` (Yocto `qcom-multimedia-image`, gst-plugins-imsdk-oss. Debian/Ubuntu `gstreamer1.0-plugins-qimsdk-oss`, installed through the package provider unless `--install 0`).
- `videotestsrc`, `videoconvert` (gst-plugins-base), `videoflip` (gst-plugins-good), `cmp` or `od`.
- No display or camera is needed.

## Run

```sh
cd Runner/suites/Multimedia/GSTreamer/IMSDK/IMSDK_VTransform_Format_Conversion_Validation
./run.sh
./run.sh --conversions "NV12:BGRx P010_10LE:NV12"
```

Options: `--conversions LIST`, `--width N`, `--height N` (multiples of 8), `--frames N`, `--pattern NAME`, `--max-mad N`, `--engine NAME`, `--timeout SEC`, `--require 0|1`, `--install 0|1`, `--out-dir DIR`. A format outside the `qtivtransform` pad templates is reported as FAIL before any pipeline runs. A pair that keeps the format (for example `NV12:NV12`) is rejected as FAIL, qtivtransform would pass the frames through without converting them.

The default `--max-mad 8` is provisional. Host measurements put interpolation differences between scalers at up to 3, a BT.601 versus BT.709 matrix mismatch at about 3.5 and a full versus limited range error at about 9.6, so 8 accepts scaler rounding and rejects a range error. Adjust it only with device evidence.

## Results

`IMSDK_VTransform_Format_Conversion_Validation.res` holds PASS, FAIL or SKIP. Pipeline logs are kept under `logs_IMSDK_VTransform_Format_Conversion_Validation/`, with the raw frames of failed cases.

- FAIL: a pipeline errors or hangs, the output format or size is wrong, frames are missing, or the colors do not match the reference, or the `gst-inspect-1.0` probe of an element hangs while loading, or installing the IMSDK packages on Debian/Ubuntu fails while the network is up.
- SKIP: `qtivtransform` or a reference element is not installed (on Debian/Ubuntu also when the IMSDK packages cannot be installed because the target has no network uplink), or the requested `--engine` is not built into this image.
