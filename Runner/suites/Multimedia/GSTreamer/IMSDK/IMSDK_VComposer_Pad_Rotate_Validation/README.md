# IMSDK_VComposer_Pad_Rotate_Validation

Functional test of the `rotate` sink pad property of qtivcomposer, for every rotation it offers. A landscape smpte-rp-219 input is turned and drawn into the top-right corner of a grey base. For `90CW` and `90CCW` the destination rectangle has the turned (portrait) size, so the image is not distorted. Every frame must match a software compositor reference whose input is rotated by `videoflip`. The opposite rotation is the negative control (no rotation for `180`), and a rotation of the whole output instead of the pad moves the input out of its corner.

## What it checks

1. Two inputs: a grey `--width` x `--height` base on `sink_0` and a smpte-rp-219 input of `--height` x 3/4 `--height` on `sink_1`.
2. Each `--rotations` value sets `sink_1::rotate`, with `dimensions` swapped for 90 degree turns and `position` right-aligned at the top.
3. The reference is `compositor` with the input through `videoflip method=clockwise`, `counterclockwise` or `rotate-180`. The control is the opposite rotation, or `videoflip method=none` for `180`.
4. The values are read from the sink pad properties of `gst-inspect-1.0 qtivcomposer`. A requested value this build does not offer is a SKIP that names the offered ones.
5. Every run must keep the output size from the caps, write exactly `--frames` frames and match the reference.

The z-order, alpha, layout, position and background suites cover the other qtivcomposer properties. This suite sets only `rotate`, `position` and `dimensions` on the transformed input.

## Prerequisites

- `qtivcomposer` (Yocto `qcom-multimedia-image`, gst-plugins-imsdk-oss. Debian/Ubuntu `gstreamer1.0-plugins-qimsdk-oss`, installed through the package provider unless `--install 0`). Base and overlay builds.
- `rotate`, `position` and `dimensions` listed under the `sink_%u` "Pad Properties" of `gst-inspect-1.0 qtivcomposer`.
- `videotestsrc`, `compositor` and `videoconvert` (gst-plugins-base) and `videoflip` (gst-plugins-good) for the software reference, `cmp` or `od` for the frame comparison.
- No display or camera is needed.

## Run

```sh
cd Runner/suites/Multimedia/GSTreamer/IMSDK/IMSDK_VComposer_Pad_Rotate_Validation
./run.sh
./run.sh --rotations 90CW --formats RGBA
```

Options: `--rotations "90CW 90CCW 180"`, `--formats "f1 f2"`, `--width N`, `--height N` (multiples of 32, width at least the height), `--frames N`, `--max-mad N`, `--engine NAME`, `--timeout SEC`, `--require 0|1`, `--install 0|1`, `--out-dir DIR`.

The default `--max-mad 8` is provisional, as for the other qtivcomposer suites. Adjust it only with device evidence.

## Results

`IMSDK_VComposer_Pad_Rotate_Validation.res` holds PASS, FAIL or SKIP. Pipeline logs are kept under `logs_IMSDK_VComposer_Pad_Rotate_Validation/`, with the raw frames of failed cases.

- FAIL: the pipeline fails or hangs, the output size from the caps is not kept, the frame count is wrong, the input is not rotated as requested, the software reference cannot tell the expected output from the control, an option value is invalid, `qtivcomposer` is missing with `--require 1`, installing the IMSDK packages on Debian/Ubuntu fails while the network is up, or `gst-inspect-1.0` of an element failed or hangs while loading.
- SKIP: `qtivcomposer` or a reference element is not installed (on Debian/Ubuntu also when the IMSDK packages cannot be installed because the target has no network uplink), `gst-inspect-1.0` lists none of the needed sink pad properties or values, neither `cmp` nor `od` is installed, or the requested `--engine` is not built into this image.
