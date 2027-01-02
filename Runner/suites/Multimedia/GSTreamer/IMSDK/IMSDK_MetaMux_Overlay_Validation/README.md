# IMSDK_MetaMux_Overlay_Validation

Functional test of detection metadata muxed into video by the Qualcomm IM SDK metadata muxer `qtimetamux` and drawn by the overlay element `qtivoverlay`.

## What it checks

Each frame gets its own boxes through `qtimetamux mode=async` (three frames of one or two boxes by default, one touching the top edge), and `qtivoverlay` draws them into solid RGBA frames at 640x480, 1280x720 and 1920x1080. On every frame:

1. Every visible edge band of a box, at the pixel position of its relative rectangle, holds the box colour along at least 90% of the edge.
2. The middle of the label tag holds the box colour in at least a fifth of its pixels. The tag is 40 pixels high and 24 pixels per label character at 1080 lines, scaled to the frame height, above the box, or below it when there is no room above.
3. The inside of every box and the frame outside the boxes and tags keep the background.

## Prerequisites

- `qtimetamux` and `qtivoverlay` (Yocto `qcom-multimedia-image`, gst-plugins-imsdk-oss. Debian/Ubuntu `gstreamer1.0-plugins-qimsdk-oss`, installed through the package provider unless `--install 0`). Base and overlay builds.
- `videotestsrc`, `filesrc` and `filesink`, `od` to read the frames.
- No display, camera or model is needed.

## Run

```sh
cd Runner/suites/Multimedia/GSTreamer/IMSDK/IMSDK_MetaMux_Overlay_Validation
./run.sh
./run.sh --cases "1920x1080"
```

Options: `--meta "f0 f1 ..."` (opaque colours, labels starting with a letter), `--cases "WxH ..."`, `--background 0xRRGGBB`, `--band N`, `--timeout SEC`, `--require 0|1`, `--install 0|1`, `--out-dir DIR` (no spaces). `./run.sh --help` lists the syntax and defaults.

## Results

`IMSDK_MetaMux_Overlay_Validation.res` holds PASS, FAIL or SKIP. The metadata input, the pipeline logs and, for a failing case, the RGBA capture are kept under `logs_IMSDK_MetaMux_Overlay_Validation/`.

- FAIL: a pipeline fails or hangs, the capture misses frames, a box from the metadata is not outlined at its position, its label tag is missing, or the inside of a box or the rest of the frame changed, an option value is invalid, an element is missing with `--require 1`, installing the IMSDK packages on Debian/Ubuntu fails while the network is up, or `gst-inspect-1.0` of an element failed or hangs while loading.
- SKIP: an element the test needs is not installed (on Debian/Ubuntu also when the IMSDK packages cannot be installed because the target has no network uplink).
