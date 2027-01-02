# IMSDK_VOverlay_Text_Validation

Functional test of the text strings of the Qualcomm IM SDK overlay element `qtivoverlay` (`strings` property).

## What it checks

Each case draws one or two strings of a given font size and colour on a solid RGBA stream (640x480, 1280x720 and 1920x1080 by default, and a long string that is wider than the text blit, which the element draws at a reduced size and scales back). In the first and last frame:

1. Outside the string areas (string length x font size wide, 1.25 x font size high) every pixel keeps the background.
2. Each string area holds at least length x fontsize² / 16 pixels of the string colour, spanning at least (length - 1) x 0.4 x font size columns and half the font size in rows.
3. The first glyph pixel starts within a quarter of the font size of the requested position horizontally and within 0.3 x font size vertically, so a shifted string fails.

The available fonts (`fc-list`) are logged, the element draws the text with cairo.

## Prerequisites

- `qtivoverlay` (Yocto `qcom-multimedia-image`, gst-plugins-imsdk-oss. Debian/Ubuntu `gstreamer1.0-plugins-qimsdk-oss`, installed through the package provider unless `--install 0`). Base and overlay builds.
- `qtivtransform` (same package). `qtivoverlay` draws only into dma-buf frames and offers no buffer pool, so `qtivtransform`, a passthrough here, gives the source its dma-buf pool; `videoconvert` packs the frames again before they are written.
- `videotestsrc` and `filesink` (gst-plugins-base), `od` to read the frames, a font installed for cairo.
- No display or camera is needed.

## Run

```sh
cd Runner/suites/Multimedia/GSTreamer/IMSDK/IMSDK_VOverlay_Text_Validation
./run.sh
./run.sh --cases "1920x1080:100,100,64,HELLO"
```

Options: `--cases "WxH:X,Y,FONTSIZE,TEXT[+...]"`, `--colors "c1 c2"`, `--background 0xRRGGBB`, `--frames N`, `--timeout SEC`, `--require 0|1`, `--install 0|1`, `--out-dir DIR` (no spaces). `./run.sh --help` lists the case syntax and defaults.

## Results

`IMSDK_VOverlay_Text_Validation.res` holds PASS, FAIL or SKIP. Pipeline logs are kept under `logs_IMSDK_VOverlay_Text_Validation/`, with the raw frames of failed cases.

- FAIL: a pipeline fails or hangs, the capture misses frames, a string is missing, too small or shifted, or text is drawn outside the string areas, an option value is invalid, `qtivoverlay` is missing with `--require 1`, installing the IMSDK packages on Debian/Ubuntu fails while the network is up, or `gst-inspect-1.0` of an element failed or hangs while loading.
- SKIP: `qtivoverlay` or a GStreamer element the test needs is not installed (on Debian/Ubuntu also when the IMSDK packages cannot be installed because the target has no network uplink), or `od` is not installed.
