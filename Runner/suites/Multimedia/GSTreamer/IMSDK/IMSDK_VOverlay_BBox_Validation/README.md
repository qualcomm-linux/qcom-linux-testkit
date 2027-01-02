# IMSDK_VOverlay_BBox_Validation

Functional test of the bounding boxes of the Qualcomm IM SDK overlay element `qtivoverlay` (`bboxes` property).

## What it checks

Each case draws one or more boxes, in three distinct colours, on a solid RGBA `videotestsrc` stream (640x480, 1280x720 and 1920x1080 by default, with boxes that run past the right and bottom edge of the frame). In the first and last frame:

1. Inside every box, apart from a band of `--band` pixels along the edges, and outside every box, each pixel keeps the background.
2. Every visible edge band holds the box colour (closer to it than to the background) in at least a quarter of its pixels, along at least 90% of the edge. Edges outside the frame are not checked.
3. A mismatch that holds the expected colour with red and blue swapped is reported as such.

## Prerequisites

- `qtivoverlay` (Yocto `qcom-multimedia-image`, gst-plugins-imsdk-oss. Debian/Ubuntu `gstreamer1.0-plugins-qimsdk-oss`, installed through the package provider unless `--install 0`). Base and overlay builds.
- `qtivtransform` (same package). `qtivoverlay` draws only into dma-buf frames and offers no buffer pool, so `qtivtransform`, a passthrough here, gives the source its dma-buf pool; `videoconvert` packs the frames again before they are written.
- `videotestsrc` and `filesink` (gst-plugins-base), `od` to read the frames.
- No display or camera is needed.

## Run

```sh
cd Runner/suites/Multimedia/GSTreamer/IMSDK/IMSDK_VOverlay_BBox_Validation
./run.sh
./run.sh --cases "1280x720:100,100,300,200" --frames 8
```

Options: `--cases "WxH:X,Y,W,H[+X,Y,W,H...]"`, `--colors "c1 c2 c3"`, `--background 0xRRGGBB`, `--frames N`, `--band N`, `--timeout SEC`, `--require 0|1`, `--install 0|1`, `--out-dir DIR` (no spaces). `./run.sh --help` lists the case syntax and defaults.

## Results

`IMSDK_VOverlay_BBox_Validation.res` holds PASS, FAIL or SKIP. Pipeline logs are kept under `logs_IMSDK_VOverlay_BBox_Validation/`, with the raw frames of failed cases.

- FAIL: a pipeline fails or hangs, the capture misses frames, a box edge has no outline, the inside of a box or the area outside the boxes changed, an option value is invalid, `qtivoverlay` is missing with `--require 1`, installing the IMSDK packages on Debian/Ubuntu fails while the network is up, or `gst-inspect-1.0` of an element failed or hangs while loading.
- SKIP: `qtivoverlay` or a GStreamer element the test needs is not installed (on Debian/Ubuntu also when the IMSDK packages cannot be installed because the target has no network uplink), or `od` is not installed.
