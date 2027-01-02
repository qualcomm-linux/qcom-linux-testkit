# IMSDK_VOverlay_Image_Input_Validation

Functional test of the Qualcomm IM SDK overlay element `qtivoverlay` on still image input.

## What it checks

Per case:

1. A solid PNG image is encoded with `pngenc`.
2. Control: the PNG is decoded with `pngdec` alone and must give back one image of the input colour, so a change in the overlay output is the element's.
3. The decoded PNG runs through `qtivoverlay` with bounding boxes (`box:`) and filled masks, or one inverse mask, and is encoded as PNG again.
4. The output PNG is decoded: every mask holds its colour (inverse: the frame holds the mask colour and the shape the background), the inside of every box and the rest of the image keep the input colour, and every box edge holds an outline of the box colour along at least 90% of its length.

## Prerequisites

- `qtivoverlay` (Yocto `qcom-multimedia-image`, gst-plugins-imsdk-oss. Debian/Ubuntu `gstreamer1.0-plugins-qimsdk-oss`, installed through the package provider unless `--install 0`). Base and overlay builds.
- `qtivtransform` (same package). `qtivoverlay` draws only into dma-buf frames and offers no buffer pool, so `qtivtransform`, a passthrough here, gives the decoder its dma-buf pool.
- `videotestsrc`, `videoconvert`, `filesrc` and `filesink` (gst-plugins-base), `pngenc` and `pngdec` (gst-plugins-good), `od` to read the frames.
- No display or camera is needed.

## Run

```sh
cd Runner/suites/Multimedia/GSTreamer/IMSDK/IMSDK_VOverlay_Image_Input_Validation
./run.sh
./run.sh --cases "1920x1080:fill:box:100,100,640,480+poly:1000,200,1600,300,1300,900"
```

Options: `--cases "WxH:fill|inv:SHAPE[+SHAPE...]"` with SHAPE `box:X,Y,W,H`, `rect:X,Y,W,H`, `circle:CX,CY,R` or `poly:X0,Y0,...`, `--colors "c1 c2 c3"`, `--background 0xRRGGBB`, `--band N`, `--tolerance N`, `--timeout SEC`, `--require 0|1`, `--install 0|1`, `--out-dir DIR` (no spaces). `./run.sh --help` lists the case syntax and defaults.

## Results

`IMSDK_VOverlay_Image_Input_Validation.res` holds PASS, FAIL or SKIP. Pipeline logs are kept under `logs_IMSDK_VOverlay_Image_Input_Validation/`, with the raw frames of failed cases.

- FAIL: the PNG round trip without the element does not give back the input, the overlay pipeline fails or hangs, the output PNG does not decode to one image of the input size, a shape or box outline is missing or the rest of the image changed, an option value is invalid, `qtivoverlay` is missing with `--require 1`, installing the IMSDK packages on Debian/Ubuntu fails while the network is up, or `gst-inspect-1.0` of an element failed or hangs while loading.
- SKIP: `qtivoverlay` or a GStreamer element the test needs is not installed (on Debian/Ubuntu also when the IMSDK packages cannot be installed because the target has no network uplink), or `od` is not installed.
