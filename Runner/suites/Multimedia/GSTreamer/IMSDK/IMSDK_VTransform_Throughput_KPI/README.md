# IMSDK_VTransform_Throughput_KPI

KPI of the throughput of the Qualcomm IM SDK video transform element `qtivtransform`, in frames per second.

## What it checks

Each case is `IN:WxH:OP:OUT[@WxH]`, where `OP` is `none`, `90CW`, `90CCW`, `180`, `flip-h` or `flip-v`. The defaults are 1080p NV12 rotation by 180 and 90 degrees (real-time preview), 1080p NV12 to RGBA and 4K NV12 to 1080p.

1. The source alone (`videotestsrc ! fakesink sync=false`) is timed, to show how fast the input can be produced.
2. `videotestsrc num-buffers=N ! qtivtransform ! <out caps> ! identity ! fpsdisplaysink video-sink=fakesink sync=false` runs `--warmup` unmeasured passes and `--samples` measured ones.
3. Each pass must deliver exactly `N` frames (counted by `identity`). The rate is the `fpsdisplaysink` average, or the wall time of the pipeline when fpsdisplaysink is not installed.
4. The median, minimum and maximum are logged in fps with the time per frame, and written to `kpi.tsv`. A median below `--min-fps` fails, unless the source alone is slower than the goal, which is reported as SKIP because the rate cannot be judged.

## Prerequisites

- `qtivtransform` (Yocto `qcom-multimedia-image`, gst-plugins-imsdk-oss. Debian/Ubuntu `gstreamer1.0-plugins-qimsdk-oss`, installed through the package provider unless `--install 0`).
- `videotestsrc`, `identity`, `fakesink`, optionally `fpsdisplaysink` (gst-plugins-bad).
- No display or camera is needed.

## Run

```sh
cd Runner/suites/Multimedia/GSTreamer/IMSDK/IMSDK_VTransform_Throughput_KPI
./run.sh
./run.sh --cases "NV12:1920x1080:180:NV12" --min-fps 60
```

Options: `--cases LIST`, `--frames N`, `--samples N`, `--warmup N`, `--min-fps N` (0 = report only), `--pattern NAME`, `--engine NAME`, `--timeout SEC`, `--require 0|1`, `--install 0|1`, `--out-dir DIR`. A case that changes nothing (`none` with the same format and size) is rejected as FAIL, qtivtransform would pass the frames through and the rate would not be a transform rate.

The default `--min-fps 30` goal is provisional until per-SoC device baselines exist. Use `--min-fps 0` to collect a baseline without a verdict.

## Results

`IMSDK_VTransform_Throughput_KPI.res` holds PASS, FAIL or SKIP. Pipeline logs are kept under `logs_IMSDK_VTransform_Throughput_KPI/`, with the rate table `kpi.tsv`.

- FAIL: a pass fails or loses frames, or the median rate is below the goal, or the `gst-inspect-1.0` probe of an element hangs while loading, or installing the IMSDK packages on Debian/Ubuntu fails while the network is up.
- SKIP: `qtivtransform` or a reference element is not installed (on Debian/Ubuntu also when the IMSDK packages cannot be installed because the target has no network uplink), or the requested `--engine` is not built into this image.
- SKIP for one case: the source alone cannot reach the goal rate.
