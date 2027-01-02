# IMSDK_VOverlay_Throughput_KPI

Throughput KPI of the Qualcomm IM SDK overlay element `qtivoverlay` drawing privacy masks into 1080p streams.

## What it checks

Default cases: a rectangle, a polygon and an inverse polygon mask in RGBA, and the inverse polygon in NV12, all 1920x1080, on a free-running solid source into `fakesink sync=false`.

1. The source alone is timed first.
2. `--warmup` passes run and are not counted, then `--samples` passes are measured with `fpsdisplaysink` (or the wall time when it is not installed). Every pass must deliver all `--frames` frames, counted by an `identity` after the element.
3. The median rate is compared with `--min-fps`. When the source alone is slower than the goal, the time the overlay adds per frame over the source is compared with the frame time of the goal instead.

The table `kpi.tsv` holds the median, minimum and maximum rate, the source rate and the added time per case.

## Prerequisites

- `qtivoverlay` (Yocto `qcom-multimedia-image`, gst-plugins-imsdk-oss. Debian/Ubuntu `gstreamer1.0-plugins-qimsdk-oss`, installed through the package provider unless `--install 0`). Base and overlay builds.
- `qtivtransform` (same package). `qtivoverlay` draws only into dma-buf frames and offers no buffer pool, so `qtivtransform`, a passthrough here, gives the source its dma-buf pool. The source-only rate is measured through the same chain.
- `videotestsrc`, `identity` and `fakesink` (GStreamer core and gst-plugins-base), `fpsdisplaysink` (gst-plugins-bad) for the rate when installed.
- No display or camera is needed.

## Run

```sh
cd Runner/suites/Multimedia/GSTreamer/IMSDK/IMSDK_VOverlay_Throughput_KPI
./run.sh
./run.sh --cases "polygon:NV12:3840x2160" --min-fps 15
```

Options: `--cases "OPERATION:FORMAT:WxH"` with OPERATION `rectangle`, `circle`, `polygon` or `inverse` and FORMAT `RGBA` or `NV12`, `--frames N`, `--samples N`, `--warmup N`, `--min-fps N`, `--timeout SEC`, `--require 0|1`, `--install 0|1`, `--out-dir DIR` (no spaces). `./run.sh --help` lists the case syntax and defaults.

## Results

`IMSDK_VOverlay_Throughput_KPI.res` holds PASS, FAIL or SKIP. Pipeline logs are kept under `logs_IMSDK_VOverlay_Throughput_KPI/`, with the raw frames of failed cases.

- FAIL: a pass fails, hangs or loses frames, the median rate is below the goal (or the added time per frame above the goal frame time), an option value is invalid, `qtivoverlay` is missing with `--require 1`, installing the IMSDK packages on Debian/Ubuntu fails while the network is up, or `gst-inspect-1.0` of an element failed or hangs while loading.
- SKIP: `qtivoverlay` or a GStreamer element the test needs is not installed (on Debian/Ubuntu also when the IMSDK packages cannot be installed because the target has no network uplink), or `od` is not installed.
