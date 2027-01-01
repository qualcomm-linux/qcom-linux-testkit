# IMSDK_VTransform_Concurrency

Concurrency test of the Qualcomm IM SDK video transform element `qtivtransform`. Several pipelines run at the same time, each in its own process.

## What it checks

Instance `i` runs operation `(i-1) mod 4` on a live 30 fps `videotestsrc`:

- rotate=90CW RGBA, flip-horizontal NV12, NV12 to RGBA at half size, crop of the centre quarter NV12.

1. A software reference and a control frame are made per operation before the run.
2. All instances start together, and their start and end times must show that they ran at the same time (otherwise the result is SKIP with the timing, increase `--frames`).
3. Every instance must reach EOS, negotiate its output size and format, write exactly `--frames` frames and match its reference.
4. The kernel log of the run must have no msm/KGSL GPU fault or hang and no oops or warning in the GPU or dma-buf code. Faults of other drivers are logged as warnings.

## Prerequisites

- `qtivtransform` (Yocto `qcom-multimedia-image`, gst-plugins-imsdk-oss. Debian/Ubuntu `gstreamer1.0-plugins-qimsdk-oss`, installed through the package provider unless `--install 0`).
- `videotestsrc`, `videoconvert`, `videoscale` (gst-plugins-base), `videoflip`, `videocrop` (gst-plugins-good), `dmesg` for the kernel check, `cmp` or `od`.
- No display or camera is needed.

## Run

```sh
cd Runner/suites/Multimedia/GSTreamer/IMSDK/IMSDK_VTransform_Concurrency
./run.sh
./run.sh --instances 8 --width 1280 --height 720
```

Options: `--instances N`, `--width N`, `--height N` (multiples of 16), `--frames N`, `--pattern NAME`, `--max-mad N`, `--engine NAME`, `--timeout SEC`, `--require 0|1`, `--install 0|1`, `--out-dir DIR`.

The default `--max-mad 8` is provisional. Host measurements put interpolation differences between scalers at up to 3, a BT.601 versus BT.709 matrix mismatch at about 3.5 and a full versus limited range error at about 9.6, so 8 accepts scaler rounding and rejects a range error. Adjust it only with device evidence.

## Results

`IMSDK_VTransform_Concurrency.res` holds PASS, FAIL or SKIP. Pipeline logs are kept under `logs_IMSDK_VTransform_Concurrency/`, with the raw frames of failed cases.

- FAIL: an instance fails, hangs or produces the wrong size, frame count or content while the others run, or a GPU or dma-buf kernel fault is logged, or the `gst-inspect-1.0` probe of an element hangs while loading, or installing the IMSDK packages on Debian/Ubuntu fails while the network is up.
- SKIP: `qtivtransform` or a reference element is not installed (on Debian/Ubuntu also when the IMSDK packages cannot be installed because the target has no network uplink), or the requested `--engine` is not built into this image.
