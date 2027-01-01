# IMSDK_VTransform_Stability

Stability test of the Qualcomm IM SDK video transform element `qtivtransform`. Many pipelines run back to back.

## What it checks

1. A software reference and a control frame are made for each operation (rotate=90CW RGBA, flip-horizontal NV12, NV12 to RGBA at half size, crop NV12).
2. One warm-up pipeline runs first and is not counted, then a kernel log mark is taken. The live dma-buf object count (debugfs `dma_buf/bufinfo`) is sampled after the warm-up and after every cycle of the four operations, so a leak in only one of them raises every sample.
3. `--iterations` pipelines run, iteration `i` with operation `(i-1) mod 4`. Each must reach EOS, negotiate its output size and format, write every frame and match its reference. Every failing iteration is logged with its evidence and the run continues. No new iteration starts once `--max-seconds` have passed, and the verdict then covers the iterations that ran.
4. The dma-buf series must not grow steadily: the median and the trimmed mean growth per cycle, scaled over the run, may not both exceed `--leak-tolerance` objects. A one-off step from another dma-buf user does not count. The kernel log must have no GPU or dma-buf fault.

The duration of each passing iteration is logged with its minimum, median and maximum. Without root or a mounted debugfs the dma-buf trend is not checked and the PASS message says so.

## Prerequisites

- `qtivtransform` (Yocto `qcom-multimedia-image`, gst-plugins-imsdk-oss. Debian/Ubuntu `gstreamer1.0-plugins-qimsdk-oss`, installed through the package provider unless `--install 0`).
- `videotestsrc`, `videoconvert`, `videoscale` (gst-plugins-base), `videoflip`, `videocrop` (gst-plugins-good), `dmesg` and debugfs for the kernel and leak checks, `cmp` or `od`.
- No display or camera is needed.

## Run

```sh
cd Runner/suites/Multimedia/GSTreamer/IMSDK/IMSDK_VTransform_Stability
./run.sh
./run.sh --iterations 500 --max-seconds 0
```

Options: `--iterations N`, `--leak-tolerance N`, `--max-seconds N` (default 900, 0 = no limit), `--width N`, `--height N` (multiples of 16), `--frames N`, `--pattern NAME`, `--max-mad N`, `--engine NAME`, `--timeout SEC`, `--require 0|1`, `--install 0|1`, `--out-dir DIR`.

The default `--max-mad 8` is provisional. Host measurements put interpolation differences between scalers at up to 3, a BT.601 versus BT.709 matrix mismatch at about 3.5 and a full versus limited range error at about 9.6, so 8 accepts scaler rounding and rejects a range error. Adjust it only with device evidence. The default `--leak-tolerance 16` is also provisional, with the default 100 iterations (25 cycles) a leak of one buffer in only one of the four operations exceeds it. The trend needs at least 8 iterations (2 cycles).

## Results

`IMSDK_VTransform_Stability.res` holds PASS, FAIL or SKIP. Pipeline logs are kept under `logs_IMSDK_VTransform_Stability/`, with the raw frames of failed cases.

- FAIL: any iteration fails, the warm-up fails, the dma-buf count grows steadily, or a GPU or dma-buf kernel fault is logged, or the `gst-inspect-1.0` probe of an element hangs while loading, or installing the IMSDK packages on Debian/Ubuntu fails while the network is up.
- SKIP: `qtivtransform` or a reference element is not installed (on Debian/Ubuntu also when the IMSDK packages cannot be installed because the target has no network uplink), or the requested `--engine` is not built into this image.
