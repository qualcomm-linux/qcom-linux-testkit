# IMSDK_MLVConverter_Throughput_KPI

Throughput KPI of qtimlvconverter. A free-running 1080p NV12 or RGBA source is converted to 224x224 or 640x640 UINT8 or FLOAT32 model input tensors. Each case runs a warm-up pass and several samples, reports the median, minimum and maximum rate in fps, checks that every frame left the converter as a tensor, and compares the median with the goal rate.

## What it checks

1. Each `--cases` entry `FMT:WxH:TWxTH:TYPE` converts a `videotestsrc` input of format FMT and size WxH into NHWC tensors `<<1,TH,TW,3>>` of type `u8` (UINT8), `i8` (INT8) or `f32` (FLOAT32), with the element default disposition and engine unless `--engine` is set.
2. The source runs alone first. Its rate is the ceiling the conversion can be judged against.
3. `--warmup` passes are not counted. In each of `--samples` passes an `identity` element counts the tensors leaving the converter, which must equal `--frames`, and the rate is the `fpsdisplaysink` average (or the wall time when gst-plugins-bad is not installed).
4. The median, minimum and maximum rate in fps and the time per frame in ms are printed and written to `kpi.tsv`. The median must reach `--min-fps`, unless the source alone is slower than the goal, which gives SKIP for that case.

## Prerequisites

- `qtimlvconverter` (Yocto `qcom-multimedia-image`, gst-plugins-imsdk-oss with the `ml` package config. Debian/Ubuntu `gstreamer1.0-plugins-qimsdk-oss`, installed through the package provider unless `--install 0`). Base and overlay builds.
- `videotestsrc` (gst-plugins-base), `identity` and `fakesink` (GStreamer core). `fpsdisplaysink` (gst-plugins-bad) is optional.
- No display, camera or model is needed.

## Run

```sh
cd Runner/suites/Multimedia/GSTreamer/IMSDK/IMSDK_MLVConverter_Throughput_KPI
./run.sh
./run.sh --cases "NV12:3840x2160:640x640:u8" --min-fps 30 --engine gles
```

Options: `--cases "c1 c2"`, `--frames N`, `--samples N`, `--warmup N`, `--min-fps N`, `--pattern NAME`, `--engine NAME`, `--timeout SEC`, `--require 0|1`, `--install 0|1`, `--out-dir DIR`.

The default goal of 30 fps is provisional, the real-time rate of one camera stream. Tensor values are not checked here, the functional suites do that.

## Results

`IMSDK_MLVConverter_Throughput_KPI.res` holds PASS, FAIL or SKIP. The pipeline logs and `kpi.tsv` (case, samples, median, minimum and maximum fps, source fps, goal, verdict) are kept under `logs_IMSDK_MLVConverter_Throughput_KPI/`.

- FAIL: a pass fails or hangs, the converter delivers fewer tensors than frames, the median rate is below `--min-fps` while the source alone is faster, an option value is invalid, `qtimlvconverter` is missing with `--require 1`, installing the IMSDK packages on Debian/Ubuntu fails while the network is up, or `gst-inspect-1.0` of an element failed or hangs while loading.
- SKIP: `qtimlvconverter` or a reference element is not installed (on Debian/Ubuntu also when the IMSDK packages cannot be installed because the target has no network uplink), the requested `--engine` is not built into this image, or the source alone is slower than the goal.
