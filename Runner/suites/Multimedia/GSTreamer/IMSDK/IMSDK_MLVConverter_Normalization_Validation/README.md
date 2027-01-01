# IMSDK_MLVConverter_Normalization_Validation

Functional test of the qtimlvconverter FLOAT32 and INT8 conversion with the mean and sigma properties. A solid colour video is converted to FLOAT32 tensors with default and per-channel mean and sigma values and to INT8 tensors. Every value must match the conversion the element implements, (x / 255 - mean) * sigma for FLOAT32 and x - 128 for INT8, for an input channel value x from 0 to 255.

## What it checks

1. A `videotestsrc` solid colour (`--color`, default 0x2080C0) is converted to NHWC tensors `<<1,192,256,3>>` of type FLOAT32 (`f32`) or INT8 (`i8`).
2. `f32:M/M/M:S/S/S` sets `mean` and `sigma` to the R, G and B values. The default cases cover the defaults (mean 0, sigma 1), a common [-1, 1] scaling and different values per channel, so values that ignore the properties, divide by sigma or apply a value to the wrong channel fail.
3. The expected value per channel is (x / 255 - mean) * sigma for FLOAT32 and x - 128 for INT8, with x taken from a `videoconvert` conversion of the same input. The tolerance is `--tolerance` / 255 times the largest sigma for FLOAT32.
4. Every value of every tensor must match, and exactly `--frames` tensors must be written.

## Prerequisites

- `qtimlvconverter` (Yocto `qcom-multimedia-image`, gst-plugins-imsdk-oss with the `ml` package config. Debian/Ubuntu `gstreamer1.0-plugins-qimsdk-oss`, installed through the package provider unless `--install 0`). Base and overlay builds.
- `videotestsrc` and `videoconvert` (gst-plugins-base) and `od` (coreutils or BusyBox).
- No display, camera or model is needed.

## Run

```sh
cd Runner/suites/Multimedia/GSTreamer/IMSDK/IMSDK_MLVConverter_Normalization_Validation
./run.sh
./run.sh --cases "f32:0.485/0.456/0.406:4.367/4.464/4.444" --engine gles
```

Options: `--cases "c1 c2"`, `--formats "f1 f2"`, `--color 0xRRGGBB`, `--width N`, `--height N`, `--tensor-width N`, `--tensor-height N`, `--frames N`, `--tolerance N`, `--engine NAME`, `--timeout SEC`, `--require 0|1`, `--install 0|1`, `--out-dir DIR`.

The expected formula is the one in the element and engine sources: mean is subtracted after scaling to 0-1 and sigma multiplies. The property descriptions call sigma a divisor and give both a 0 to 255 range, so a value set by that description gives other tensors. The default `--tolerance 2` is provisional.

## Results

`IMSDK_MLVConverter_Normalization_Validation.res` holds PASS, FAIL or SKIP. Pipeline logs are kept under `logs_IMSDK_MLVConverter_Normalization_Validation/`, with the tensor files of failed cases.

- FAIL: the pipeline fails or hangs, a tensor value is not the normalized colour, the tensor count differs from the frame count, the software reference fails, an option value is invalid, `qtimlvconverter` is missing with `--require 1`, installing the IMSDK packages on Debian/Ubuntu fails while the network is up, or `gst-inspect-1.0` of an element failed or hangs while loading.
- SKIP: `qtimlvconverter` or a reference element is not installed (on Debian/Ubuntu also when the IMSDK packages cannot be installed because the target has no network uplink), `od` is not installed, the requested `--engine`, `mean` or `sigma` is not built into this image.
