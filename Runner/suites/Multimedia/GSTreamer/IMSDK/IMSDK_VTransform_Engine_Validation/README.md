# IMSDK_VTransform_Engine_Validation

Use-case test of the `engine` property of the Qualcomm IM SDK video transform element `qtivtransform`. It switches through every converter engine the build offers.

## What it checks

The engines are read from `gst-inspect-1.0 qtivtransform` (`gles`, `c2d`, `fcv`, `ocv`, as built, `none` excluded). For every engine and operation:

- `rotate`: RGBA `rotate=90CW` against `videoflip clockwise`, control counter-clockwise.
- `scale-convert`: NV12 to RGBA at half size against `videoconvert ! videoscale`, control mirrored.
- `flip`: NV12 `flip-vertical=true` against `videoflip vertical-flip`, control horizontal.

Each pipeline runs with `GST_DEBUG=video-converter-engine:4`, and its log must contain the creation message of the selected engine (`Created GLES Converter`, `Created C2D converter`, `Created FastCV Converter`, `Created OpenCV Converter`), proving the setting took effect. The output size, frame count and content are then checked as in the other transform tests. An engine requested with `--engines` but not built into the image is recorded as SKIP.

## Prerequisites

- `qtivtransform` (Yocto `qcom-multimedia-image`, gst-plugins-imsdk-oss. Debian/Ubuntu `gstreamer1.0-plugins-qimsdk-oss`, installed through the package provider unless `--install 0`).
- `videotestsrc`, `videoconvert`, `videoscale` (gst-plugins-base), `videoflip` (gst-plugins-good), `cmp` or `od`.
- No display or camera is needed.

## Run

```sh
cd Runner/suites/Multimedia/GSTreamer/IMSDK/IMSDK_VTransform_Engine_Validation
./run.sh
./run.sh --engines gles --operations rotate
```

Options: `--engines LIST`, `--operations LIST`, `--width N`, `--height N` (multiples of 8), `--frames N`, `--pattern NAME`, `--max-mad N`, `--timeout SEC`, `--require 0|1`, `--install 0|1`, `--out-dir DIR`.

The default `--max-mad 8` is provisional. Host measurements put interpolation differences between scalers at up to 3, a BT.601 versus BT.709 matrix mismatch at about 3.5 and a full versus limited range error at about 9.6, so 8 accepts scaler rounding and rejects a range error. Adjust it only with device evidence.

## Results

`IMSDK_VTransform_Engine_Validation.res` holds PASS, FAIL or SKIP. Pipeline logs are kept under `logs_IMSDK_VTransform_Engine_Validation/`, with the raw frames of failed cases.

- FAIL: the selected engine was not created, the plugin offers no engine, or a pipeline, size, frame count or content check fails, or the `gst-inspect-1.0` probe of an element hangs while loading, or installing the IMSDK packages on Debian/Ubuntu fails while the network is up.
- SKIP: `qtivtransform` or a reference element is not installed (on Debian/Ubuntu also when the IMSDK packages cannot be installed because the target has no network uplink). An engine named in `--engines` that is not built into this image is recorded as SKIP for that engine.
