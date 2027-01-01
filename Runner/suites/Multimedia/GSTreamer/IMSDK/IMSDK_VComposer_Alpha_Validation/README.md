# IMSDK_VComposer_Alpha_Validation

Functional test of the qtivcomposer alpha pad property. A full-size spokes input is blended over a full-size smpte-rp-219 input with each alpha value, and every frame must match a software compositor reference blended with the same alpha. A clearly different alpha is the negative control, so an ignored alpha fails for every value and an inverted alpha fails for values away from 0.5, such as the default 0.25. The top input is the black and white spokes pattern: its edges are in luma only, so the check does not depend on how the element resamples NV12 chroma when it blends in RGB.

## What it checks

1. Two full-size inputs, the top one with `sink_1::alpha=<value>`.
2. The reference is `compositor` with the same alpha. The control uses alpha 0 for values of 0.5 and above and alpha 1 below 0.5, so an ignored alpha (opaque top input) fails for every value. An inverted alpha (1 - alpha) gives the same frame at 0.5 and is caught only by values away from 0.5, such as the default 0.25, so keep one such value in `--alphas`.
3. Every run must keep the input size, write exactly `--frames` frames and match the reference.

## Prerequisites

- `qtivcomposer` (Yocto `qcom-multimedia-image`, gst-plugins-imsdk-oss. Debian/Ubuntu `gstreamer1.0-plugins-qimsdk-oss`, installed through the package provider unless `--install 0`). Base and overlay builds.
- `videotestsrc`, `compositor` and `videoconvert` (gst-plugins-base) for the software reference, `cmp` or `od` for the frame comparison.
- No display or camera is needed.

## Run

```sh
cd Runner/suites/Multimedia/GSTreamer/IMSDK/IMSDK_VComposer_Alpha_Validation
./run.sh
./run.sh --formats NV12 --width 640 --height 480
```

Options: `--alphas ...`, `--formats "f1 f2"`, `--width N`, `--height N` (multiples of 16), `--frames N`, `--max-mad N`, `--engine NAME`, `--timeout SEC`, `--require 0|1`, `--install 0|1`, `--out-dir DIR`.

The default `--max-mad 8` is provisional, as for the qtivtransform suites: it accepts scaler and blending rounding and rejects a wrong layer, colour or blend. Adjust it only with device evidence.

## Results

`IMSDK_VComposer_Alpha_Validation.res` holds PASS, FAIL or SKIP. Pipeline logs are kept under `logs_IMSDK_VComposer_Alpha_Validation/`, with the raw frames of failed cases.

- FAIL: the pipeline fails or hangs, the output size changes, the frame count is wrong or the blend does not match the alpha, the software reference cannot tell the expected output from the control, an option value is invalid, `qtivcomposer` is missing with `--require 1`, installing the IMSDK packages on Debian/Ubuntu fails while the network is up, or `gst-inspect-1.0` of an element failed or hangs while loading.
- SKIP: `qtivcomposer` or a reference element is not installed (on Debian/Ubuntu also when the IMSDK packages cannot be installed because the target has no network uplink), neither `cmp` nor `od` is installed, or the requested `--engine` is not built into this image.
