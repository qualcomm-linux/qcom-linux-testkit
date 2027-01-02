# IMSDK_VOverlay_Stability

Stability test of the Qualcomm IM SDK overlay element `qtivoverlay`: overlay pipelines run back to back for many iterations.

## What it checks

Iteration `i` draws privacy mask `(i-1) mod 4` (rectangle, circle, polygon, inverse polygon) after one warm-up iteration that is not counted.

1. Every iteration must reach EOS, write exactly `--frames` frames and hold its mask in the first and last frame.
2. The live dma-buf object count (debugfs `dma_buf/bufinfo`) is sampled after every cycle of four masks and must not grow steadily by more than `--leak-tolerance` objects over the run. The trend is skipped with a warning when debugfs is not readable.
3. The kernel log must have no GPU or dma-buf fault.

The run stops starting iterations at the `--max-seconds` budget, and the summary names how many ran.

## Prerequisites

- `qtivoverlay` (Yocto `qcom-multimedia-image`, gst-plugins-imsdk-oss. Debian/Ubuntu `gstreamer1.0-plugins-qimsdk-oss`, installed through the package provider unless `--install 0`). Base and overlay builds.
- `qtivtransform` (same package). `qtivoverlay` draws only into dma-buf frames and offers no buffer pool, so `qtivtransform`, a passthrough here, gives the source its dma-buf pool; `videoconvert` packs the frames again before they are written.
- `videotestsrc` and `filesink` (gst-plugins-base), `od` to read the frames, `dmesg` for the kernel check, root and a mounted debugfs for the dma-buf trend.
- No display or camera is needed.

## Run

```sh
cd Runner/suites/Multimedia/GSTreamer/IMSDK/IMSDK_VOverlay_Stability
./run.sh
./run.sh --iterations 400 --max-seconds 3600
```

Options: `--iterations N`, `--leak-tolerance N`, `--max-seconds N`, `--width N`, `--height N` (multiples of 8), `--frames N`, `--tolerance N`, `--timeout SEC`, `--require 0|1`, `--install 0|1`, `--out-dir DIR` (no spaces). `./run.sh --help` lists the case syntax and defaults.

## Results

`IMSDK_VOverlay_Stability.res` holds PASS, FAIL or SKIP. Pipeline logs are kept under `logs_IMSDK_VOverlay_Stability/`, with the raw frames of failed cases.

- FAIL: the warm-up or any iteration fails, hangs, loses frames or draws the wrong mask, the live dma-buf objects grow steadily, a GPU or dma-buf kernel fault is logged, an option value is invalid, `qtivoverlay` is missing with `--require 1`, installing the IMSDK packages on Debian/Ubuntu fails while the network is up, or `gst-inspect-1.0` of an element failed or hangs while loading.
- SKIP: `qtivoverlay` or a GStreamer element the test needs is not installed (on Debian/Ubuntu also when the IMSDK packages cannot be installed because the target has no network uplink), or `od` is not installed.
