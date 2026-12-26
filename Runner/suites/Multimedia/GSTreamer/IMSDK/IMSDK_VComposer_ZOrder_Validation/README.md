# IMSDK_VComposer_ZOrder_Validation

Functional test of the qtivcomposer zorder pad property. A three-quarter size input is placed with the position and dimensions pad properties over the centre of a full-size input and the zorder is set both ways: above, its pattern must cover the centre, below, the full-size input must hide it. Every frame must match a software compositor reference with the same order, the opposite order is the negative control. The small input is the black and white spokes pattern: its edges are in luma only, so the check does not depend on how the element resamples NV12 chroma when it blends in RGB.

## What it checks

1. A full-size smpte-rp-219 input and a three-quarter size spokes input placed in the centre with `sink_1::position` and `sink_1::dimensions` set to its own size. Without dimensions the element draws no destination rectangle and stretches the input over the output, IMSDK_VComposer_Position_Default_Size_Validation covers that case.
2. `--orders above`: `sink_0::zorder=0 sink_1::zorder=1`, the small input must be visible. `below`: the zorders are swapped, the full-size input must hide it.
3. The reference is `compositor` with the same zorders, the control with the opposite ones.
4. Every run must keep the full-size output, write exactly `--frames` frames and match the reference.

## Prerequisites

- `qtivcomposer` (Yocto `qcom-multimedia-image`, gst-plugins-imsdk-oss. Debian/Ubuntu `gstreamer1.0-plugins-qimsdk-oss`, installed through the package provider unless `--install 0`). Base and overlay builds.
- `videotestsrc`, `compositor` and `videoconvert` (gst-plugins-base) for the software reference, `cmp` or `od` for the frame comparison.
- No display or camera is needed.

## Run

```sh
cd Runner/suites/Multimedia/GSTreamer/IMSDK/IMSDK_VComposer_ZOrder_Validation
./run.sh
./run.sh --formats NV12 --width 640 --height 480
```

Options: `--orders ...`, `--formats "f1 f2"`, `--width N`, `--height N` (multiples of 16), `--frames N`, `--max-mad N`, `--engine NAME`, `--timeout SEC`, `--require 0|1`, `--install 0|1`, `--out-dir DIR`.

The default `--max-mad 8` is provisional, as for the qtivtransform suites: it accepts scaler and blending rounding and rejects a wrong layer, colour or blend. Adjust it only with device evidence.

## Results

`IMSDK_VComposer_ZOrder_Validation.res` holds PASS, FAIL or SKIP. Pipeline logs are kept under `logs_IMSDK_VComposer_ZOrder_Validation/`, with the raw frames of failed cases.

- FAIL: the pipeline fails or hangs, the output size is not that of the full-size input, the frame count is wrong or the inputs are stacked in the wrong order, the software reference cannot tell the expected output from the control, an option value is invalid, `qtivcomposer` is missing with `--require 1`, installing the IMSDK packages on Debian/Ubuntu fails while the network is up, or `gst-inspect-1.0` of an element failed or hangs while loading.
- SKIP: `qtivcomposer` or a reference element is not installed (on Debian/Ubuntu also when the IMSDK packages cannot be installed because the target has no network uplink), neither `cmp` nor `od` is installed, or the requested `--engine` is not built into this image.
