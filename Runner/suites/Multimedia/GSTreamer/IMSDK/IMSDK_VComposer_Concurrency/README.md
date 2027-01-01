# IMSDK_VComposer_Concurrency

Concurrency test of the Qualcomm IM SDK video composer element `qtivcomposer`. Several composing pipelines run at the same time, each in its own process, and share the GPU.

## What it checks

Instance `i` runs composition `(i-1) mod 4` of `videotestsrc` inputs played at 30 fps:

- grid: two inputs (smpte-rp-219, gradient) scaled to half size side by side with position and dimensions, RGBA, output `--width` x `--height`/2. The control swaps the cells.
- overlay: a three-quarter size black and white spokes input on the first pad, raised by zorder above a full-size smpte-rp-219 input on the second pad, against pad order, NV12. The control uses the opposite zorder, which is also what a composer that ignores zorder draws.
- blend: a full-size checkers-8 input over smpte-rp-219 with alpha 0.25, RGBA. The control is opaque.
- background: a half-size smpte-rp-219 input in the centre of a 0x2080C0FF background, NV12. The control has the default black background. The corner pixels must also match the reference within `--max-mad` per channel, so a slightly wrong fill colour is not averaged away.

1. A software reference and a control frame are made per composition before the run, the grid reference scaled with a bilinear filter as the GPU samples.
2. All instances start together, and their start and end times must show that they ran at the same time for at least half of the stream (otherwise the result is SKIP with the timing, increase `--frames`).
3. Every instance must reach EOS, negotiate its output size and format, write exactly `--frames` frames and match its reference.
4. The kernel log of the run must have no msm/KGSL GPU fault or hang and no oops or warning in the GPU or dma-buf code. Faults of other drivers are logged as warnings.

The sources are not live: a clock-synced sink plays them at 30 fps. A live aggregator outputs on a deadline and may repeat a frame, which would break the exact frame count without any defect.

## Prerequisites

- `qtivcomposer` (Yocto `qcom-multimedia-image`, gst-plugins-imsdk-oss. Debian/Ubuntu `gstreamer1.0-plugins-qimsdk-oss`, installed through the package provider unless `--install 0`). Base and overlay builds.
- `videotestsrc`, `compositor`, `videoscale` and `videoconvert` (gst-plugins-base) for the software reference, `dmesg` for the kernel check, `cmp` or `od`.
- No display or camera is needed.

## Run

```sh
cd Runner/suites/Multimedia/GSTreamer/IMSDK/IMSDK_VComposer_Concurrency
./run.sh
./run.sh --instances 8 --width 1280 --height 704
```

Options: `--instances N`, `--width N`, `--height N` (multiples of 32), `--frames N`, `--max-mad N`, `--engine NAME`, `--timeout SEC`, `--require 0|1`, `--install 0|1`, `--out-dir DIR`.

The default `--max-mad 8` is provisional, as for the other qtivcomposer suites. Adjust it only with device evidence.

## Results

`IMSDK_VComposer_Concurrency.res` holds PASS, FAIL or SKIP. Pipeline logs are kept under `logs_IMSDK_VComposer_Concurrency/`, with the raw frames of failed cases.

- FAIL: an instance fails, hangs or produces the wrong size, frame count or content while the others run, a GPU or dma-buf kernel fault is logged, the software reference cannot tell the expected output from the control, an option value is invalid, `qtivcomposer` is missing with `--require 1`, installing the IMSDK packages on Debian/Ubuntu fails while the network is up, or `gst-inspect-1.0` of an element failed or hangs while loading.
- SKIP: `qtivcomposer` or a reference element is not installed (on Debian/Ubuntu also when the IMSDK packages cannot be installed because the target has no network uplink), neither `cmp` nor `od` is installed, or the requested `--engine` is not built into this image.
- SKIP: the instances did not run together long enough, increase `--frames`.
