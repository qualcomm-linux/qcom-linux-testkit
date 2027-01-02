# IMSDK_VComposer_Position_Default_Size_Validation

Functional test of the qtivcomposer position pad property with the dimensions pad property left at its default. The element documents that dimensions of 0 mean the input size, so a half-size input placed with only `sink_0::position` must appear unscaled at that position in an output whose size is set in the caps. Every frame must match a software compositor reference with the input at its own size. The negative control is the input stretched over the whole output, which is what the converter draws when it gets no destination rectangle.

## What it checks

1. One half-size smpte-rp-219 input with `sink_0::position=<X,Y>` and no `sink_0::dimensions`, output caps `--width` x `--height`, default black background.
2. `--placements center` puts it at `--width`/4, `--height`/4, `corner` at the bottom-right corner.
3. The reference is `compositor` with the input at its own size at the same position. The control is `compositor` with the input stretched over the whole output.
4. Every run must keep the output size from the caps, write exactly `--frames` frames and match the reference. A frame close to the control means the position was ignored and the input stretched.

The layout, z-order, alpha and background suites set the dimensions explicitly, so a failure here does not affect them.

## Prerequisites

- `qtivcomposer` (Yocto `qcom-multimedia-image`, gst-plugins-imsdk-oss. Debian/Ubuntu `gstreamer1.0-plugins-qimsdk-oss`, installed through the package provider unless `--install 0`). Base and overlay builds.
- `videotestsrc`, `compositor` and `videoconvert` (gst-plugins-base) for the software reference, `cmp` or `od` for the frame comparison.
- No display or camera is needed.

## Run

```sh
cd Runner/suites/Multimedia/GSTreamer/IMSDK/IMSDK_VComposer_Position_Default_Size_Validation
./run.sh
./run.sh --placements corner --formats NV12
```

Options: `--placements "center corner"`, `--formats "f1 f2"`, `--width N`, `--height N` (multiples of 16), `--frames N`, `--max-mad N`, `--engine NAME`, `--timeout SEC`, `--require 0|1`, `--install 0|1`, `--out-dir DIR`.

The default `--max-mad 8` is provisional, as for the other qtivcomposer suites. Adjust it only with device evidence.

## Results

`IMSDK_VComposer_Position_Default_Size_Validation.res` holds PASS, FAIL or SKIP. Pipeline logs are kept under `logs_IMSDK_VComposer_Position_Default_Size_Validation/`, with the raw frames of failed cases.

- FAIL: the pipeline fails or hangs, the output size from the caps is not kept, the frame count is wrong, the input is not drawn unscaled at its position, the software reference cannot tell the expected output from the control, an option value is invalid, `qtivcomposer` is missing with `--require 1`, installing the IMSDK packages on Debian/Ubuntu fails while the network is up, or `gst-inspect-1.0` of an element failed or hangs while loading.
- SKIP: `qtivcomposer` or a reference element is not installed (on Debian/Ubuntu also when the IMSDK packages cannot be installed because the target has no network uplink), neither `cmp` nor `od` is installed, or the requested `--engine` is not built into this image.
