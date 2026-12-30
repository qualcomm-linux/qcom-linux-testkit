# IMSDK_MetaMux_Stability

Stability test of the Qualcomm IM SDK metadata muxer `qtimetamux` and metadata extractor `qtimlmetaextractor`: pipelines run back to back for many iterations.

## What it checks

Iteration `i` muxes metadata stream `((i-1) mod 9)+1` (the streams of IMSDK_MetaMux_Concurrency) into 640x480 video, NV12 on odd iterations and RGBA on even ones. Every iteration must finish and give back on every frame its own box with the frame timestamp. The run stops starting iterations at the `--max-seconds` budget, and the summary names how many ran and the iteration durations.

## Prerequisites

- `qtimetamux` and `qtimlmetaextractor` (Yocto `qcom-multimedia-image`, gst-plugins-imsdk-oss. Debian/Ubuntu `gstreamer1.0-plugins-qimsdk-oss`, installed through the package provider unless `--install 0`). Base and overlay builds.
- `videotestsrc`, `filesrc` and `filesink` (GStreamer core and gst-plugins-base).
- No display, camera or model is needed.

## Run

```sh
cd Runner/suites/Multimedia/GSTreamer/IMSDK/IMSDK_MetaMux_Stability
./run.sh
./run.sh --iterations 1000 --max-seconds 3600
```

Options: `--iterations N`, `--max-seconds N`, `--frames N`, `--timeout SEC`, `--require 0|1`, `--install 0|1`, `--out-dir DIR` (no spaces). `./run.sh --help` lists the syntax and defaults.

## Results

`IMSDK_MetaMux_Stability.res` holds PASS, FAIL or SKIP. The metadata input, the extractor output and the pipeline logs are kept under `logs_IMSDK_MetaMux_Stability/`.

- FAIL: any iteration fails or hangs or a frame carries another box or timestamp, an option value is invalid, an element is missing with `--require 1`, installing the IMSDK packages on Debian/Ubuntu fails while the network is up, or `gst-inspect-1.0` of an element failed or hangs while loading.
- SKIP: an element the test needs is not installed (on Debian/Ubuntu also when the IMSDK packages cannot be installed because the target has no network uplink).
