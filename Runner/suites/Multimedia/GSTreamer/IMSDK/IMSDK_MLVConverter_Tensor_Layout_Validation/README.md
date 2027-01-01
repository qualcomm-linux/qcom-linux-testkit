# IMSDK_MLVConverter_Tensor_Layout_Validation

Functional test of the qtimlvconverter tensor layout. A solid colour video with a different value in every channel is converted to UINT8 tensors in NHWC (interleaved) and NCHW (one plane per channel) layout, with 3 and 4 channels and the regular (RGB) and reverse (BGR) subpixel-layout. Every tensor value must match the colour of a software conversion of the same input in the expected channel order, and one tensor must be written per frame.

## What it checks

1. A `videotestsrc` solid colour (`--color`, default 0x2080C0) in each `--formats` format is converted by `qtimlvconverter` to `neural-network/tensors,type=UINT8` of `--tensor-width` x `--tensor-height` (default 256x192, the input aspect ratio, so the image fills the tensor).
2. Each `--cases` entry sets the layout (`nhwc` dimensions `<<1,H,W,C>>`, `nchw` `<<1,C,H,W>>`), the channel count (3, or 4 with alpha 255) and `subpixel-layout` (`regular` R G B, `reverse` B G R).
3. The expected colour is the centre pixel of a `videoconvert` conversion of the same input, so a YUV input includes the colour conversion. The channels must differ from each other and from 255 by more than twice `--tolerance`, so a swapped channel cannot match.
4. Every value of every tensor must be within `--tolerance` of the expected value of its channel, and exactly `--frames` tensors must be written. The first mismatching values and the observed range per channel are printed.

## Prerequisites

- `qtimlvconverter` (Yocto `qcom-multimedia-image`, gst-plugins-imsdk-oss with the `ml` package config. Debian/Ubuntu `gstreamer1.0-plugins-qimsdk-oss`, installed through the package provider unless `--install 0`). Base and overlay builds.
- `videotestsrc` and `videoconvert` (gst-plugins-base) and `od` (coreutils or BusyBox).
- No display, camera or model is needed.

## Run

```sh
cd Runner/suites/Multimedia/GSTreamer/IMSDK/IMSDK_MLVConverter_Tensor_Layout_Validation
./run.sh
./run.sh --cases "nchw:3:reverse" --formats NV12 --engine gles
```

Options: `--cases "c1 c2"`, `--formats "f1 f2"`, `--color 0xRRGGBB`, `--width N`, `--height N`, `--tensor-width N`, `--tensor-height N`, `--frames N`, `--tolerance N`, `--engine NAME`, `--timeout SEC`, `--require 0|1`, `--install 0|1`, `--out-dir DIR`.

The default `--tolerance 6` is provisional: it accepts rounding of the GPU colour conversion and rejects any channel swap, because the default colour channels differ by at least 63. The case `nchw:4:regular` can be selected but is not a default: qtimlvconverter offers only interleaved four-channel formats, so a planar four-channel tensor is outside the documented layouts.

## Results

`IMSDK_MLVConverter_Tensor_Layout_Validation.res` holds PASS, FAIL or SKIP. Pipeline logs are kept under `logs_IMSDK_MLVConverter_Tensor_Layout_Validation/`, with the tensor files of failed cases.

- FAIL: the pipeline fails or hangs, a tensor value is not the expected channel value, the tensor count differs from the frame count, the software reference fails, an option value is invalid, `qtimlvconverter` is missing with `--require 1`, installing the IMSDK packages on Debian/Ubuntu fails while the network is up, or `gst-inspect-1.0` of an element failed or hangs while loading.
- SKIP: `qtimlvconverter` or a reference element is not installed (on Debian/Ubuntu also when the IMSDK packages cannot be installed because the target has no network uplink), `od` is not installed, the requested `--engine` or a `subpixel-layout` value is not built into this image.
