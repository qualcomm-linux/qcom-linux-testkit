# IMSDK_VComposer_Throughput_KPI

KPI of the Qualcomm IM SDK video composer element `qtivcomposer`: how many frames per second it composes for video wall cases.

## What it checks

Each `--cases` entry `N:FMT:WxH` composes N free-running `videotestsrc` inputs of format FMT and size WxH, each scaled with position and dimensions into a cell of a 2x2 grid, into a WxH output of the same format. The defaults are four and two 1080p NV12 inputs and four 1080p RGBA inputs into a 1080p output.

1. The N sources alone run once into discarding sinks, so a source that cannot reach the goal is reported instead of blamed on the composer.
2. `--warmup` passes run unmeasured, then `--samples` measured passes. Every pass must deliver exactly `--frames` frames out of `qtivcomposer`, counted per buffer with an `identity` element.
3. The rate of a pass is the fpsdisplaysink average, or the wall-clock rate when fpsdisplaysink (gst-plugins-bad) is not installed. The median, minimum and maximum in fps and the time per frame in ms are printed and written to `kpi.tsv`.
4. The median must reach `--min-fps` (30 fps by default, real-time video). `--min-fps 0` reports the rates without a goal.

The goal is provisional until device data exists.

## Prerequisites

- `qtivcomposer` (Yocto `qcom-multimedia-image`, gst-plugins-imsdk-oss. Debian/Ubuntu `gstreamer1.0-plugins-qimsdk-oss`, installed through the package provider unless `--install 0`). Base and overlay builds.
- `videotestsrc`, `identity` and `fakesink`. `fpsdisplaysink` (gst-plugins-bad) is optional.
- No display or camera is needed.

## Run

```sh
cd Runner/suites/Multimedia/GSTreamer/IMSDK/IMSDK_VComposer_Throughput_KPI
./run.sh
./run.sh --cases "4:NV12:3840x2160" --min-fps 0
```

Options: `--cases "N:FMT:WxH ..."`, `--frames N`, `--samples N`, `--warmup N`, `--min-fps N`, `--pattern NAME`, `--engine NAME`, `--timeout SEC`, `--require 0|1`, `--install 0|1`, `--out-dir DIR`.

## Results

`IMSDK_VComposer_Throughput_KPI.res` holds PASS, FAIL or SKIP. The KPI table is printed and kept as `logs_IMSDK_VComposer_Throughput_KPI/kpi.tsv`, with the pass logs.

- FAIL: a pass fails or hangs, `qtivcomposer` delivers fewer frames than it received, the median is below the goal while the sources alone reach it, a format is not offered by `qtivcomposer`, an option value is invalid, `qtivcomposer` is missing with `--require 1`, installing the IMSDK packages on Debian/Ubuntu fails while the network is up, or `gst-inspect-1.0` of an element failed or hangs while loading.
- SKIP: the sources alone stay below the goal, `qtivcomposer` or a GStreamer core element is not installed (on Debian/Ubuntu also when the IMSDK packages cannot be installed because the target has no network uplink), or the requested `--engine` is not built into this image.
