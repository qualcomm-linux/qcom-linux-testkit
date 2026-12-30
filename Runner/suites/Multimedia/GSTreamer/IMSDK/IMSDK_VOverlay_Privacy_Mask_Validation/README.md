# IMSDK_VOverlay_Privacy_Mask_Validation

Functional test of the privacy masks of the Qualcomm IM SDK overlay element `qtivoverlay` (`masks` property): polygons, rectangles and circles, filled and inverse.

## What it checks

The default cases draw polygons of 4, 5, 6 and 7 edges as filled masks and as inverse masks at 640x480, 1280x720 and 1920x1080, a rectangle and a circle together, an inverse rectangle, an inverse circle, and a rectangle with alpha 0x80. In the first and last frame, with a band along every outline left unchecked (the element draws masks in a smaller blit and scales it, the band width follows the blit scale):

1. fill: every pixel inside a mask holds its colour, every pixel outside holds the background.
2. inv: every pixel outside the shape holds the mask colour, every pixel inside holds the background.
3. half: the mask holds the colour blended with the background at alpha 128/255.

A mismatch that holds the expected colour with red and blue swapped is reported as such.

## Prerequisites

- `qtivoverlay` (Yocto `qcom-multimedia-image`, gst-plugins-imsdk-oss. Debian/Ubuntu `gstreamer1.0-plugins-qimsdk-oss`, installed through the package provider unless `--install 0`). Base and overlay builds.
- `qtivtransform` (same package). `qtivoverlay` draws only into dma-buf frames and offers no buffer pool, so `qtivtransform`, a passthrough here, gives the source its dma-buf pool; `videoconvert` packs the frames again before they are written.
- `videotestsrc` and `filesink` (gst-plugins-base), `od` to read the frames.
- No display or camera is needed.

## Run

```sh
cd Runner/suites/Multimedia/GSTreamer/IMSDK/IMSDK_VOverlay_Privacy_Mask_Validation
./run.sh
./run.sh --cases "1280x720:inv:poly:300,100,900,150,1000,600,200,500"
```

Options: `--cases "WxH:fill|inv|half:SHAPE[+SHAPE...]"` with SHAPE `rect:X,Y,W,H`, `circle:CX,CY,R` or `poly:X0,Y0,...`, `--colors "c1 c2 c3"`, `--background 0xRRGGBB`, `--frames N`, `--tolerance N`, `--timeout SEC`, `--require 0|1`, `--install 0|1`, `--out-dir DIR` (no spaces). `./run.sh --help` lists the case syntax and defaults.

## Results

`IMSDK_VOverlay_Privacy_Mask_Validation.res` holds PASS, FAIL or SKIP. Pipeline logs are kept under `logs_IMSDK_VOverlay_Privacy_Mask_Validation/`, with the raw frames of failed cases.

- FAIL: a pipeline fails or hangs, the capture misses frames, a mask is missing, misplaced, of the wrong colour, not inverted or not blended, an option value is invalid, `qtivoverlay` is missing with `--require 1`, installing the IMSDK packages on Debian/Ubuntu fails while the network is up, or `gst-inspect-1.0` of an element failed or hangs while loading.
- SKIP: `qtivoverlay` or a GStreamer element the test needs is not installed (on Debian/Ubuntu also when the IMSDK packages cannot be installed because the target has no network uplink), or `od` is not installed.
