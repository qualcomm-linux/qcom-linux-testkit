# IMSDK_MetaMux_Concurrency

Concurrency test of the Qualcomm IM SDK metadata muxer `qtimetamux` and metadata extractor `qtimlmetaextractor`. Several pipelines run at the same time, each in its own process.

## What it checks

Instance `i` muxes metadata stream `i` into 640x480 video (NV12 for odd instances, RGBA for even ones) played at 30 fps by `identity sync=true`. Stream `i` has one box per frame with the label `stream<i>`, an id of `i*100000+frame`, its own colour and row, moving one pixel per frame.

1. All instances start together, and their start and end times must show that they ran at the same time for at least half of the stream. Pipelines that did not overlap are a FAIL.
2. Every instance must finish and give back on every frame its own box, never another instance's, with the frame timestamp.

## Prerequisites

- `qtimetamux` and `qtimlmetaextractor` (Yocto `qcom-multimedia-image`, gst-plugins-imsdk-oss. Debian/Ubuntu `gstreamer1.0-plugins-qimsdk-oss`, installed through the package provider unless `--install 0`). Base and overlay builds.
- `videotestsrc`, `identity`, `filesrc` and `filesink` (GStreamer core and gst-plugins-base).
- No display, camera or model is needed.

## Run

```sh
cd Runner/suites/Multimedia/GSTreamer/IMSDK/IMSDK_MetaMux_Concurrency
./run.sh
./run.sh --instances 8 --frames 300
```

Options: `--instances N` (2 to 9), `--frames N` (at least 30), `--timeout SEC`, `--require 0|1`, `--install 0|1`, `--out-dir DIR` (no spaces). `./run.sh --help` lists the syntax and defaults.

## Results

`IMSDK_MetaMux_Concurrency.res` holds PASS, FAIL or SKIP. The metadata input, the extractor output and the pipeline logs are kept under `logs_IMSDK_MetaMux_Concurrency/`.

- FAIL: an instance fails or hangs, a frame carries another box or timestamp, or the instances did not run together for half of the stream, an option value is invalid, an element is missing with `--require 1`, installing the IMSDK packages on Debian/Ubuntu fails while the network is up, or `gst-inspect-1.0` of an element failed or hangs while loading.
- SKIP: an element the test needs is not installed (on Debian/Ubuntu also when the IMSDK packages cannot be installed because the target has no network uplink).
