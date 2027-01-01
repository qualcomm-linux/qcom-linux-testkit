# IMSDK_MLPostProcess_Segmentation_Validation

Functional test of `qtimlpostprocess` segmentation with the `deeplab-argmax` module, without a model. `qtimlvconverter` turns a solid colour into a FLOAT32 tensor and `qtimlpostprocess` draws the segmentation mask of that tensor. Each case checks the class picked for every tensor element, the label colour drawn for it, the mask frame size and where the mask lands.

## What it checks

1. A `videotestsrc` solid colour (`COLOR` of a case) is converted by `qtimlvconverter` to FLOAT32 `<<1,H,W,3>>`. Every element holds the three channel values in tensor order, R G B with `subpixel-layout=regular` and B G R with `reverse`.
2. `deeplab-argmax` gives every element the class of its largest channel, 0, 1 or 2. The mask must be the colour of that class from a JSON labels file written to the evidence directory (`--label-colors`, opaque 0xRRGGBBFF).
3. The mask frame (`video/x-raw,format=RGBA`) must have the tensor size: 256x192 for the 4x3 cases (320x240 input) and 256x256 for the 2x1 cases (320x160 input).
4. With a 2x1 input the image fills half of the square tensor, in the top rows for `top-left` and in the middle for `centre`. The mask must cover that image region only, and the padding must stay transparent (0/0/0/0). A module that segments the padding draws class 0 there and fails.
5. Every pixel of every frame is checked, except `--border` pixels at the inner edge of the image region. Exactly `--frames` mask frames must be written.

The reverse case and the three colours give different classes, so a mask that ignores the tensor values, the channel order or the labels file fails.

## Prerequisites

- `qtimlvconverter` and `qtimlpostprocess` with the `deeplab-argmax` module (Yocto `qcom-multimedia-image`, gst-plugins-imsdk-oss. Debian/Ubuntu `gstreamer1.0-plugins-qimsdk-oss`, installed through the package provider unless `--install 0`). Base and overlay builds.
- `videotestsrc` (gst-plugins-base) and `od` (coreutils or BusyBox). The mask is drawn with cairo, which needs a font on the image.
- No display, camera or model is needed.

## Run

```sh
cd Runner/suites/Multimedia/GSTreamer/IMSDK/IMSDK_MLPostProcess_Segmentation_Validation
./run.sh
./run.sh --cases "0x2050D0:regular:centre:2x1" --label-colors "0xFF0000FF 0x00FF00FF 0x0000FFFF"
```

Options: `--cases "c1 c2"`, `--label-colors "c0 c1 c2"`, `--frames N`, `--tolerance N`, `--border N`, `--timeout SEC`, `--require 0|1`, `--install 0|1`, `--out-dir DIR`.

## Results

`IMSDK_MLPostProcess_Segmentation_Validation.res` holds PASS, FAIL or SKIP. Pipeline logs and the labels file are kept under `logs_IMSDK_MLPostProcess_Segmentation_Validation/`, with the mask frames of failed cases.

- FAIL: the pipeline fails or hangs, the mask frame size, class colour or region is wrong, the padding is not transparent, the frame count differs, an option value is invalid, `qtimlpostprocess` is installed with no module file at all (only its built-in `none` and `embeddings` entries, so the modules package is not installed), an element or the module is missing with `--require 1`, installing the IMSDK packages on Debian/Ubuntu fails while the network is up, or `gst-inspect-1.0` of an element failed or hangs while loading.
- SKIP: `qtimlvconverter`, `qtimlpostprocess`, the `deeplab-argmax` module (while other modules are installed), `videotestsrc` or `od` is not installed (on Debian/Ubuntu also when the IMSDK packages cannot be installed because the target has no network uplink), or the requested subpixel layout or disposition is not built into this image.
