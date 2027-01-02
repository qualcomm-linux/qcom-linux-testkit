# IMSDK_VTransform_Crop_Validation

Functional test of the `crop` property of the Qualcomm IM SDK video transform element `qtivtransform`.

## What it checks

For every crop window `X,Y,W,H` (optionally `:OWxOH` to scale the window to a larger output, a digital zoom) and raw format (`RGBA`, `NV12`):

1. A reference frame is cut with `videocrop` (and scaled with `videoscale` for a zoom), and a control frame is the same window shifted 32 pixels sideways. The two must differ by more than four times the content limit.
2. `videotestsrc ! qtivtransform crop=<X,Y,W,H> ! video/x-raw,format=<fmt>,width=<W or OW>,height=<H or OH> ! videoconvert ! BGR ! filesink` runs to EOS within the timeout.
3. The `qtivtransform` source pad negotiates the window or zoom size.
4. The capture holds exactly `--frames` complete frames.
5. The first and last frames match the reference and are closer to it than to the control, so an ignored crop origin or size fails.

Windows need even `X` and `Y`, `W` and `H` in multiples of 8, and must fit the input. The crop is set when the pipeline starts. Changing it while playing is not covered.

## Prerequisites

- `qtivtransform` (Yocto `qcom-multimedia-image`, gst-plugins-imsdk-oss. Debian/Ubuntu `gstreamer1.0-plugins-qimsdk-oss`, installed through the package provider unless `--install 0`).
- `videotestsrc`, `videoconvert`, `videoscale` (gst-plugins-base), `videocrop` (gst-plugins-good), `cmp` or `od`.
- No display or camera is needed.

## Run

```sh
cd Runner/suites/Multimedia/GSTreamer/IMSDK/IMSDK_VTransform_Crop_Validation
./run.sh
./run.sh --crops "0,0,640,360 640,360,640,360:1920x1080" --width 1920 --height 1080
```

Options: `--crops LIST`, `--formats LIST`, `--width N`, `--height N` (multiples of 8), `--frames N`, `--pattern NAME`, `--max-mad N`, `--engine NAME`, `--timeout SEC`, `--require 0|1`, `--install 0|1`, `--out-dir DIR`. A whole-frame window without a new output size is rejected as FAIL, qtivtransform would pass the frames through without cropping.

The default `--max-mad 8` is provisional. Host measurements put interpolation differences between scalers at up to 3, a BT.601 versus BT.709 matrix mismatch at about 3.5 and a full versus limited range error at about 9.6, so 8 accepts scaler rounding and rejects a range error. Adjust it only with device evidence.

## Results

`IMSDK_VTransform_Crop_Validation.res` holds PASS, FAIL or SKIP. Pipeline logs are kept under `logs_IMSDK_VTransform_Crop_Validation/`, with the raw frames of failed cases.

- FAIL: a pipeline errors or hangs, the output size is wrong, frames are missing, or the content is not the requested window, or the `gst-inspect-1.0` probe of an element hangs while loading, or installing the IMSDK packages on Debian/Ubuntu fails while the network is up.
- SKIP: `qtivtransform` or a reference element is not installed (on Debian/Ubuntu also when the IMSDK packages cannot be installed because the target has no network uplink), or the requested `--engine` is not built into this image.
