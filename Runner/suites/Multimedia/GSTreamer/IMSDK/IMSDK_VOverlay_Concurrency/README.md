# IMSDK_VOverlay_Concurrency

Concurrency test of the Qualcomm IM SDK overlay element `qtivoverlay`. Several overlay pipelines run at the same time, each in its own process.

## What it checks

Instance `i` draws privacy mask `(i-1) mod 4` (a filled rectangle, circle or five-point polygon, or the polygon as an inverse mask) on a solid RGBA background played at 30 fps by a clock-synced sink.

1. All instances start together, and their start and end times must show that they ran at the same time for at least half of the stream. Pipelines that did not overlap are a FAIL, the instances are started together and a missing overlap means they did not stream at the same time.
2. Every instance must reach EOS, write exactly `--frames` frames and hold its own mask (not another instance's) in the first, middle and last frame.
3. The kernel log of the run must have no msm/KGSL GPU fault or hang and no oops or warning in the GPU or dma-buf code.

## Prerequisites

- `qtivoverlay` (Yocto `qcom-multimedia-image`, gst-plugins-imsdk-oss. Debian/Ubuntu `gstreamer1.0-plugins-qimsdk-oss`, installed through the package provider unless `--install 0`). Base and overlay builds.
- `qtivtransform` (same package). `qtivoverlay` draws only into dma-buf frames and offers no buffer pool, so `qtivtransform`, a passthrough here, gives the source its dma-buf pool; `videoconvert` packs the frames again before they are written.
- `videotestsrc` and `filesink` (gst-plugins-base), `od` to read the frames, `dmesg` for the kernel check.
- No display or camera is needed.

## Run

```sh
cd Runner/suites/Multimedia/GSTreamer/IMSDK/IMSDK_VOverlay_Concurrency
./run.sh
./run.sh --instances 8 --width 1280 --height 720
```

Options: `--instances N`, `--width N`, `--height N` (multiples of 8), `--frames N` (at least 30), `--tolerance N`, `--timeout SEC`, `--require 0|1`, `--install 0|1`, `--out-dir DIR` (no spaces). `./run.sh --help` lists the case syntax and defaults.

## Results

`IMSDK_VOverlay_Concurrency.res` holds PASS, FAIL or SKIP. Pipeline logs are kept under `logs_IMSDK_VOverlay_Concurrency/`, with the raw frames of failed cases.

- FAIL: an instance fails, hangs, loses frames or draws the wrong mask while the others run, the instances did not run together for half of the stream, a GPU or dma-buf kernel fault is logged, an option value is invalid, `qtivoverlay` is missing with `--require 1`, installing the IMSDK packages on Debian/Ubuntu fails while the network is up, or `gst-inspect-1.0` of an element failed or hangs while loading.
- SKIP: `qtivoverlay` or a GStreamer element the test needs is not installed (on Debian/Ubuntu also when the IMSDK packages cannot be installed because the target has no network uplink), or `od` is not installed.
