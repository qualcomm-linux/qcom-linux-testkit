# IMSDK_VComposer_Pad_Flip_Validation

Functional test of the `flip-horizontal` and `flip-vertical` sink pad properties of qtivcomposer. The mirrored input must stay inside its own destination rectangle: every frame must match a software compositor reference whose input is mirrored by `videoflip` before it is placed. The other mirror axis is the negative control, so an ignored or swapped flip fails, and a mirror of the whole output instead of the pad moves the input to another corner.

## What it checks

1. Two inputs: a grey `--width` x `--height` base on `sink_0` and a smpte-rp-219 input of 3/4 of that size on `sink_1`, placed in the top-right corner with `position` and `dimensions` at its own size.
2. `--flips horizontal` sets `sink_1::flip-horizontal=true`, `vertical` sets `sink_1::flip-vertical=true`, `both` sets the two.
3. The reference is `compositor` with the input through `videoflip method=horizontal-flip`, `vertical-flip` or `rotate-180`. The control is the other axis (`horizontal-flip` for `both`).
4. Every run must keep the output size from the caps, write exactly `--frames` frames and match the reference.

The z-order, alpha, layout, position and background suites cover the other qtivcomposer properties. This suite sets only `flip-horizontal`, `flip-vertical`, `position` and `dimensions` on the transformed input.

## Prerequisites

- `qtivcomposer` (Yocto `qcom-multimedia-image`, gst-plugins-imsdk-oss. Debian/Ubuntu `gstreamer1.0-plugins-qimsdk-oss`, installed through the package provider unless `--install 0`). Base and overlay builds.
- `flip-horizontal`, `flip-vertical`, `position` and `dimensions` listed under the `sink_%u` "Pad Properties" of `gst-inspect-1.0 qtivcomposer`.
- `videotestsrc`, `compositor` and `videoconvert` (gst-plugins-base) and `videoflip` (gst-plugins-good) for the software reference, `cmp` or `od` for the frame comparison.
- No display or camera is needed.

## Run

```sh
cd Runner/suites/Multimedia/GSTreamer/IMSDK/IMSDK_VComposer_Pad_Flip_Validation
./run.sh
./run.sh --flips "horizontal both" --formats NV12
```

Options: `--flips "horizontal vertical both"`, `--formats "f1 f2"`, `--width N`, `--height N` (multiples of 32), `--frames N`, `--max-mad N`, `--engine NAME`, `--timeout SEC`, `--require 0|1`, `--install 0|1`, `--out-dir DIR`.

The default `--max-mad 8` is provisional, as for the other qtivcomposer suites. Adjust it only with device evidence.

## Results

`IMSDK_VComposer_Pad_Flip_Validation.res` holds PASS, FAIL or SKIP. Pipeline logs are kept under `logs_IMSDK_VComposer_Pad_Flip_Validation/`, with the raw frames of failed cases.

- FAIL: the pipeline fails or hangs, the output size from the caps is not kept, the frame count is wrong, the input is not mirrored as requested, the software reference cannot tell the expected output from the control, an option value is invalid, `qtivcomposer` is missing with `--require 1`, installing the IMSDK packages on Debian/Ubuntu fails while the network is up, or `gst-inspect-1.0` of an element failed or hangs while loading.
- SKIP: `qtivcomposer` or a reference element is not installed (on Debian/Ubuntu also when the IMSDK packages cannot be installed because the target has no network uplink), `gst-inspect-1.0` lists none of the needed sink pad properties or values, neither `cmp` nor `od` is installed, or the requested `--engine` is not built into this image.
