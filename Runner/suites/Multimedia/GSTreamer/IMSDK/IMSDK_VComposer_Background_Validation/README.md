# IMSDK_VComposer_Background_Validation

Functional test of the qtivcomposer background property. A half-size input is placed with the position and dimensions pad properties in the centre of a larger output whose size is set in the caps, and the rest must be filled with the background colour (0xRRGGBBAA). The output size must be kept, the output corners must have the colour of a software reference with a solid colour layer below the input, and every frame must match that reference. Black is the negative control, and a colour with different red and blue values catches swapped colour channels.

## What it checks

1. One half-size smpte-rp-219 input at the centre with `sink_0::position` and `sink_0::dimensions` set to its own size, output caps `--width` x `--height`.
2. `background=<colour>` for each `--colors` value. The default 0x2080C0FF has different red and blue values, so swapped colour channels fail.
3. The reference is `compositor` with a solid `videotestsrc` colour layer below the input. The control is the default black background.
4. Every run must keep the output size from the caps. The top-left and bottom-right pixels of the first and last frames must match the reference within `--max-mad` per colour channel, a check that a whole-frame difference would dilute with the input area. Then exactly `--frames` frames must be written and match the reference.

## Prerequisites

- `qtivcomposer` (Yocto `qcom-multimedia-image`, gst-plugins-imsdk-oss. Debian/Ubuntu `gstreamer1.0-plugins-qimsdk-oss`, installed through the package provider unless `--install 0`). Base and overlay builds.
- `videotestsrc`, `compositor` and `videoconvert` (gst-plugins-base) for the software reference, `od` for the corner pixel check and `cmp` or `od` for the frame comparison.
- No display or camera is needed.

## Run

```sh
cd Runner/suites/Multimedia/GSTreamer/IMSDK/IMSDK_VComposer_Background_Validation
./run.sh
./run.sh --formats NV12 --width 640 --height 480
```

Options: `--colors ...`, `--formats "f1 f2"`, `--width N`, `--height N` (multiples of 16), `--frames N`, `--max-mad N`, `--engine NAME`, `--timeout SEC`, `--require 0|1`, `--install 0|1`, `--out-dir DIR`.

The default `--max-mad 8` is provisional, as for the qtivtransform suites: it accepts scaler and blending rounding and rejects a wrong layer, colour or blend. Adjust it only with device evidence.

## Results

`IMSDK_VComposer_Background_Validation.res` holds PASS, FAIL or SKIP. Pipeline logs are kept under `logs_IMSDK_VComposer_Background_Validation/`, with the raw frames of failed cases.

- FAIL: the pipeline fails or hangs, the output size from the caps is not kept, the frame count is wrong or the background is missing or in the wrong colour at the output corners, the software reference cannot tell the expected output from the control, an option value is invalid, `qtivcomposer` is missing with `--require 1`, installing the IMSDK packages on Debian/Ubuntu fails while the network is up, or `gst-inspect-1.0` of an element failed or hangs while loading.
- SKIP: `qtivcomposer` or a reference element is not installed (on Debian/Ubuntu also when the IMSDK packages cannot be installed because the target has no network uplink), `od` is not installed, or the requested `--engine` is not built into this image.
