# IMSDK_VOverlay_Mask_Bounds_Validation

Boundary test of the `masks` property of the Qualcomm IM SDK overlay element `qtivoverlay`.

## What it checks

A polygon mask takes 3 to 20 points, and a circle radius or rectangle side of 0 is invalid. At 640x480, in the first and last frame:

1. drawn: polygons of 3 and 20 points are filled with the mask colour, the rest of the frame keeps the background.
2. rejected: polygons of 2 and 21 points, a circle of radius 0 and a rectangle of width 0 draw nothing, and the stream still delivers every frame.
3. first: a valid rectangle listed before an invalid polygon is still drawn.

Warnings and errors of the element are logged as evidence of the rejection, they are not required.

## Prerequisites

- `qtivoverlay` (Yocto `qcom-multimedia-image`, gst-plugins-imsdk-oss. Debian/Ubuntu `gstreamer1.0-plugins-qimsdk-oss`, installed through the package provider unless `--install 0`). Base and overlay builds.
- `qtivtransform` (same package). `qtivoverlay` draws only into dma-buf frames and offers no buffer pool, so `qtivtransform`, a passthrough here, gives the source its dma-buf pool; `videoconvert` packs the frames again before they are written.
- `videotestsrc` and `filesink` (gst-plugins-base), `od` to read the frames.
- No display or camera is needed.

## Run

```sh
cd Runner/suites/Multimedia/GSTreamer/IMSDK/IMSDK_VOverlay_Mask_Bounds_Validation
./run.sh
```

Options: `--cases "EXPECT:SHAPE[+SHAPE]"` with EXPECT `drawn`, `rejected` or `first`, `--color 0xRRGGBBFF`, `--background 0xRRGGBB`, `--frames N`, `--tolerance N`, `--timeout SEC`, `--require 0|1`, `--install 0|1`, `--out-dir DIR` (no spaces). `./run.sh --help` lists the case syntax and defaults.

## Results

`IMSDK_VOverlay_Mask_Bounds_Validation.res` holds PASS, FAIL or SKIP. Pipeline logs are kept under `logs_IMSDK_VOverlay_Mask_Bounds_Validation/`, with the raw frames of failed cases.

- FAIL: a pipeline fails or hangs or stops delivering frames on an invalid mask, a valid mask is not drawn, an invalid mask is drawn, an option value is invalid, `qtivoverlay` is missing with `--require 1`, installing the IMSDK packages on Debian/Ubuntu fails while the network is up, or `gst-inspect-1.0` of an element failed or hangs while loading.
- SKIP: `qtivoverlay` or a GStreamer element the test needs is not installed (on Debian/Ubuntu also when the IMSDK packages cannot be installed because the target has no network uplink), or `od` is not installed.
