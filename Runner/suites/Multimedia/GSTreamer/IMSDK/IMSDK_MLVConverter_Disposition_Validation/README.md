# IMSDK_MLVConverter_Disposition_Validation

Functional test of the qtimlvconverter image-disposition property. A square colour with white bars on two sides (a 2:1 landscape and a 1:2 portrait input) is converted to a square UINT8 tensor. top-left must keep the aspect ratio in the top-left corner and centre in the middle, with the rest of the tensor zero, and centre-crop must fill the whole tensor with the colour because the bars are cropped away. Every area of every tensor is checked against a software conversion of the same input.

## What it checks

1. The input is a `--size` square (default 160) of `--color` (default 0x2080C0) with `videobox` white bars of half its size on the left and right (landscape, 2:1) or top and bottom (portrait, 1:2), converted to each `--formats` format.
2. The tensor is UINT8 `<<1,T,T,3>>` with T = `--tensor-size` (default 224). The image keeps its aspect ratio, so it covers half of the tensor: rows 0 to T/2-1 (top-left, landscape) or T/4 to 3T/4-1 (centre), columns for portrait, with the colour square in its middle half and zero elsewhere. centre-crop removes the bars, so the whole tensor has the colour. A stretched image has the bars across the tensor and fails. For centre-crop the outermost column (landscape) or row (portrait) on the cropped axis is not checked: GLES bilinear sampling blends the neighbouring source pixel there. All other columns or rows are checked with no unchecked band, so a crop shifted by one source pixel fails.
3. The expected colour and bar values are pixels of a `videoconvert` conversion of the same input. `--border` pixels (default 2) at each inner area edge are not checked, where scaling blends the colours (top-left and centre).
4. Every other value of every tensor must be within `--tolerance` of its area value, and exactly `--frames` tensors must be written.

## Prerequisites

- `qtimlvconverter` (Yocto `qcom-multimedia-image`, gst-plugins-imsdk-oss with the `ml` package config. Debian/Ubuntu `gstreamer1.0-plugins-qimsdk-oss`, installed through the package provider unless `--install 0`). Base and overlay builds.
- `videotestsrc` and `videoconvert` (gst-plugins-base), `videobox` (gst-plugins-good) and `od` (coreutils or BusyBox).
- No display, camera or model is needed.

## Run

```sh
cd Runner/suites/Multimedia/GSTreamer/IMSDK/IMSDK_MLVConverter_Disposition_Validation
./run.sh
./run.sh --dispositions centre --orientations portrait --formats NV12
```

Options: `--dispositions "d1 d2"`, `--orientations "o1 o2"`, `--formats "f1 f2"`, `--color 0xRRGGBB`, `--size N`, `--tensor-size N`, `--frames N`, `--tolerance N`, `--border N`, `--engine NAME`, `--timeout SEC`, `--require 0|1`, `--install 0|1`, `--out-dir DIR`.

The default `--tolerance 6` is provisional. The deprecated `stretch` disposition is not tested.

## Results

`IMSDK_MLVConverter_Disposition_Validation.res` holds PASS, FAIL or SKIP. Pipeline logs are kept under `logs_IMSDK_MLVConverter_Disposition_Validation/`, with the tensor files of failed cases.

- FAIL: the pipeline fails or hangs, a tensor area holds the wrong values, the tensor count differs from the frame count, the software reference fails, an option value is invalid, `qtimlvconverter` is missing with `--require 1`, installing the IMSDK packages on Debian/Ubuntu fails while the network is up, or `gst-inspect-1.0` of an element failed or hangs while loading.
- SKIP: `qtimlvconverter` or a reference element is not installed (on Debian/Ubuntu also when the IMSDK packages cannot be installed because the target has no network uplink), `od` is not installed, the requested `--engine` or an `image-disposition` value is not built into this image.
