# IMSDK_MetaMux_Detection_Roundtrip_Validation

Functional test of the Qualcomm IM SDK metadata muxer `qtimetamux` and metadata extractor `qtimlmetaextractor` with detection boxes.

## What it checks

A text file holds one serialized `ObjectDetection` list per frame: 1 to 3 boxes with label, id, confidence, colour and a rectangle relative to the frame. The default frames include a dotted label (`traffic.light`, which the muxer turns into a space in the ROI label and the extractor turns back) and a box that runs past the right and bottom frame edge. `qtimetamux mode=async` attaches the lines to the frames in order, `qtimlmetaextractor` serializes the attached boxes again.

For each video case (640x480 RGBA and 1920x1080 NV12 by default):

1. The extractor writes one line per frame.
2. Every frame carries exactly its own boxes, matched by id: label, confidence and colour unchanged, and the rectangle as the muxer attaches it (scaled to pixels, both corners clamped to the frame and rounded) divided by the frame size again.
3. Every line carries the frame timestamp.
4. The `--extra-frames` frames after the metadata stream ended carry no boxes.

The extractor output is read whether nested structures are quoted (older GStreamer) or in brackets.

## Prerequisites

- `qtimetamux` and `qtimlmetaextractor` (Yocto `qcom-multimedia-image`, gst-plugins-imsdk-oss. Debian/Ubuntu `gstreamer1.0-plugins-qimsdk-oss`, installed through the package provider unless `--install 0`). Base and overlay builds.
- `videotestsrc`, `filesrc` and `filesink` (GStreamer core and gst-plugins-base).
- No display, camera or model is needed.

## Run

```sh
cd Runner/suites/Multimedia/GSTreamer/IMSDK/IMSDK_MetaMux_Detection_Roundtrip_Validation
./run.sh
./run.sh --cases "1280x720:NV12" --meta "person:1:90:0xE03040FF:0.1,0.2,0.3,0.25"
```

Options: `--meta "f0 f1 ..."` (boxes `LABEL:ID:CONFIDENCE:0xRRGGBBAA:X,Y,W,H` joined with `+`, LABEL starting with a letter), `--cases "WxH:FORMAT ..."`, `--extra-frames N`, `--timeout SEC`, `--require 0|1`, `--install 0|1`, `--out-dir DIR` (no spaces). `./run.sh --help` lists the syntax and defaults.

## Results

`IMSDK_MetaMux_Detection_Roundtrip_Validation.res` holds PASS, FAIL or SKIP. The metadata input, the extractor output and the pipeline logs are kept under `logs_IMSDK_MetaMux_Detection_Roundtrip_Validation/`.

- FAIL: a pipeline fails or hangs, a line is missing or not a detection list, a frame carries other boxes, a changed label, confidence, colour or rectangle, or another timestamp, or a frame after the metadata ended still carries boxes, an option value is invalid, an element is missing with `--require 1`, installing the IMSDK packages on Debian/Ubuntu fails while the network is up, or `gst-inspect-1.0` of an element failed or hangs while loading.
- SKIP: an element the test needs is not installed (on Debian/Ubuntu also when the IMSDK packages cannot be installed because the target has no network uplink).
