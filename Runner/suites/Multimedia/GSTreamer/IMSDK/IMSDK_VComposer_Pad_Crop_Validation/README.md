# IMSDK_VComposer_Pad_Crop_Validation

Functional test of the `crop` sink pad property of qtivcomposer, which selects the source rectangle of an input. A quarter window of a smpte-rp-219 input is drawn over the whole output: `native` windows come from an input twice the output size and are drawn 1:1, `zoom` windows come from an input of the output size and are scaled up twice. Every frame must match a software compositor reference whose input is cut by `videocrop` (and scaled by `videoscale` for zoom). The neighbouring window in the same row is the negative control, so an ignored crop or a wrong crop origin fails.

## What it checks

1. Two inputs: a grey `--width` x `--height` base on `sink_0` and the smpte-rp-219 input on `sink_1`, `2*W x 2*H` for native and `W x H` for zoom.
2. Each `--crops MODE:C,R` value sets `sink_1::crop=<X,Y,W,H>` to window column C, row R of the 2 x 2 grid, with `position=<0,0>` and `dimensions` of the whole output.
3. The reference is `compositor` with the input through `videocrop` (plus `videoscale` for zoom). The control is the window of the other column in the same row.
4. Every run must keep the output size from the caps, write exactly `--frames` frames and match the reference.

The z-order, alpha, layout, position and background suites cover the other qtivcomposer properties. This suite sets only `crop`, `position` and `dimensions` on the transformed input.

## Prerequisites

- `qtivcomposer` (Yocto `qcom-multimedia-image`, gst-plugins-imsdk-oss. Debian/Ubuntu `gstreamer1.0-plugins-qimsdk-oss`, installed through the package provider unless `--install 0`). Base and overlay builds.
- `crop`, `position` and `dimensions` listed under the `sink_%u` "Pad Properties" of `gst-inspect-1.0 qtivcomposer`.
- `videotestsrc`, `compositor`, `videoconvert` and `videoscale` (gst-plugins-base) and `videocrop` (gst-plugins-good) for the software reference, `cmp` or `od` for the frame comparison.
- No display or camera is needed.

## Run

```sh
cd Runner/suites/Multimedia/GSTreamer/IMSDK/IMSDK_VComposer_Pad_Crop_Validation
./run.sh
./run.sh --crops "zoom:1,1" --formats NV12
```

Options: `--crops "native:0,0 native:1,1 zoom:0,1 zoom:1,0"`, `--formats "f1 f2"`, `--width N`, `--height N` (multiples of 32), `--frames N`, `--max-mad N`, `--engine NAME`, `--timeout SEC`, `--require 0|1`, `--install 0|1`, `--out-dir DIR`.

The default `--max-mad 8` is provisional, as for the other qtivcomposer suites. Adjust it only with device evidence.

## Results

`IMSDK_VComposer_Pad_Crop_Validation.res` holds PASS, FAIL or SKIP. Pipeline logs are kept under `logs_IMSDK_VComposer_Pad_Crop_Validation/`, with the raw frames of failed cases.

- FAIL: the pipeline fails or hangs, the output size from the caps is not kept, the frame count is wrong, the window is not cut or not drawn over the output as requested, the software reference cannot tell the expected output from the control, an option value is invalid, `qtivcomposer` is missing with `--require 1`, installing the IMSDK packages on Debian/Ubuntu fails while the network is up, or `gst-inspect-1.0` of an element failed or hangs while loading.
- SKIP: `qtivcomposer` or a reference element is not installed (on Debian/Ubuntu also when the IMSDK packages cannot be installed because the target has no network uplink), `gst-inspect-1.0` lists none of the needed sink pad properties or values, neither `cmp` nor `od` is installed, or the requested `--engine` is not built into this image.
