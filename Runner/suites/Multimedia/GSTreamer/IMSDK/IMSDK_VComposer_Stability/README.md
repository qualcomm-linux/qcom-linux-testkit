# IMSDK_VComposer_Stability

Stability test of the Qualcomm IM SDK video composer element `qtivcomposer`: composing pipelines run back to back for many iterations, and buffers must not leak.

## What it checks

1. A software reference and a control frame are made for each composition:

- grid: two inputs (smpte-rp-219, gradient) scaled to half size side by side with position and dimensions, RGBA, output `--width` x `--height`/2. The control swaps the cells.
- overlay: a three-quarter size black and white spokes input on the first pad, raised by zorder above a full-size smpte-rp-219 input on the second pad, against pad order, NV12. The control uses the opposite zorder, which is also what a composer that ignores zorder draws.
- blend: a full-size checkers-8 input over smpte-rp-219 with alpha 0.25, RGBA. The control is opaque.
- background: a half-size smpte-rp-219 input in the centre of a 0x2080C0FF background, NV12. The control has the default black background. The corner pixels must also match the reference within `--max-mad` per channel, so a slightly wrong fill colour is not averaged away.

2. One warm-up pipeline runs first and is not counted, then a kernel log mark is taken. The live dma-buf object count (debugfs `dma_buf/bufinfo`) is sampled after the warm-up and after every cycle of the four compositions, so a leak in only one of them raises every sample.
3. `--iterations` pipelines run, iteration `i` with composition `(i-1) mod 4`. Each must reach EOS, negotiate its output size and format, write every frame and match its reference. Every failing iteration is logged with its evidence and the run continues. No new iteration starts once `--max-seconds` have passed, and the verdict then covers the iterations that ran.
4. The dma-buf series must not grow steadily: the median and the trimmed mean growth per cycle, scaled over the run, may not both exceed `--leak-tolerance` objects. A one-off step from another dma-buf user does not count. With fewer than 8 iterations the trend is not judged. The kernel log must have no GPU or dma-buf fault.

The duration of each passing iteration is logged with its minimum, median and maximum. Without root or a mounted debugfs the dma-buf trend is not checked and the PASS message says so.

## Prerequisites

- `qtivcomposer` (Yocto `qcom-multimedia-image`, gst-plugins-imsdk-oss. Debian/Ubuntu `gstreamer1.0-plugins-qimsdk-oss`, installed through the package provider unless `--install 0`). Base and overlay builds.
- `videotestsrc`, `compositor`, `videoscale` and `videoconvert` (gst-plugins-base), root and debugfs for the dma-buf count, `dmesg` for the kernel check, `cmp` or `od`.
- No display or camera is needed.

## Run

```sh
cd Runner/suites/Multimedia/GSTreamer/IMSDK/IMSDK_VComposer_Stability
./run.sh
./run.sh --iterations 400 --max-seconds 3600
```

Options: `--iterations N`, `--leak-tolerance N`, `--max-seconds N`, `--width N`, `--height N` (multiples of 32), `--frames N`, `--max-mad N`, `--engine NAME`, `--timeout SEC`, `--require 0|1`, `--install 0|1`, `--out-dir DIR`.

## Results

`IMSDK_VComposer_Stability.res` holds PASS, FAIL or SKIP. Pipeline logs are kept under `logs_IMSDK_VComposer_Stability/`, with `iteration_ms.txt`, `dmabuf_series.txt` and the raw frames of failed iterations.

- FAIL: any iteration fails, the warm-up fails, the dma-buf count grows steadily, a GPU or dma-buf kernel fault is logged, the software reference cannot tell the expected output from the control, an option value is invalid, `qtivcomposer` is missing with `--require 1`, installing the IMSDK packages on Debian/Ubuntu fails while the network is up, or `gst-inspect-1.0` of an element failed or hangs while loading.
- SKIP: `qtivcomposer` or a reference element is not installed (on Debian/Ubuntu also when the IMSDK packages cannot be installed because the target has no network uplink), neither `cmp` nor `od` is installed, or the requested `--engine` is not built into this image.
