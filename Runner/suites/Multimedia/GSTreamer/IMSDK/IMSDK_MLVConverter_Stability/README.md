# IMSDK_MLVConverter_Stability

Stability test of qtimlvconverter. Conversion pipelines run back to back, cycling through an NCHW reverse layout, a centred disposition, a FLOAT32 normalization and a non-cumulative batch. Every iteration must write one tensor per frame and keep the exactly known values in its first, middle and last tensor, the live dma-buf object count sampled per cycle must not grow steadily, and the kernel log must stay free of GPU and dma-buf faults.

## What it checks

1. An unmeasured warm-up iteration runs first. Then instance or iteration i runs conversion (i-1) mod 4 of a 0x2080C0 solid colour: `layout` (320x240 RGBA to UINT8 NCHW `<<1,3,192,256>>` with `subpixel-layout=reverse`, planes B G R 192 128 32), `disposition` (a 160x160 square with white bars to 320x160, to UINT8 `<<1,224,224,3>>` with `image-disposition=centre`, the image in rows 56 to 167 and zero elsewhere), `normalize` (320x240 to FLOAT32 `<<1,192,256,3>>` with mean 0.5 and sigma 2, values (x / 255 - 0.5) * 2) and `batch` (320x240 to UINT8 `<<2,96,128,3>>` in `image-batch-non-cumulative` mode, slot 0 the colour, slot 1 zero).
2. Every iteration must finish, write exactly `--frames` tensors, and tensors 0, `--frames`/2 and the last must hold the expected values within `--tolerance`. A failing iteration prints its first wrong values and keeps its log and tensor file.
3. With root and debugfs, the live dma-buf object count is sampled after the warm-up and after every cycle of four iterations. Its steady growth over the run must stay within `--leak-tolerance`, at least 8 iterations are needed to judge it.
4. The kernel log of the run window must hold no GPU or dma-buf fault. `--max-seconds` bounds the run, the iterations finished by then are judged.

## Prerequisites

- `qtimlvconverter` (Yocto `qcom-multimedia-image`, gst-plugins-imsdk-oss with the `ml` package config. Debian/Ubuntu `gstreamer1.0-plugins-qimsdk-oss`, installed through the package provider unless `--install 0`). Base and overlay builds.
- `videotestsrc` (gst-plugins-base), `videobox` (gst-plugins-good) and `od` (coreutils or BusyBox).
- `qtimlvconverter` with `subpixel-layout` reverse, `image-disposition` centre, `mode` image-batch-non-cumulative and the `mean` and `sigma` properties, otherwise SKIP.
- Root and a mounted debugfs for the dma-buf trend and the kernel log, otherwise these checks are skipped with a warning.
- No display, camera or model is needed.

## Run

```sh
cd Runner/suites/Multimedia/GSTreamer/IMSDK/IMSDK_MLVConverter_Stability
./run.sh
./run.sh --iterations 1000 --max-seconds 3600
```

Options: `--iterations N`, `--leak-tolerance N`, `--max-seconds N`, `--frames N`, `--tolerance N`, `--engine NAME`, `--timeout SEC`, `--require 0|1`, `--install 0|1`, `--out-dir DIR`.

The default `--leak-tolerance 16` and `--tolerance 6` are provisional.

## Results

`IMSDK_MLVConverter_Stability.res` holds PASS, FAIL or SKIP. Pipeline logs are kept under `logs_IMSDK_MLVConverter_Stability/`, with the tensor files of failed cases.

- FAIL: the warm-up or an iteration fails or hangs, writes a different number of tensors than frames, a checked tensor holds wrong values, the dma-buf count grows steadily, a GPU or dma-buf fault is logged, an option value is invalid, `qtimlvconverter` is missing with `--require 1`, installing the IMSDK packages on Debian/Ubuntu fails while the network is up, or `gst-inspect-1.0` of an element failed or hangs while loading.
- SKIP: `qtimlvconverter` or a reference element is not installed (on Debian/Ubuntu also when the IMSDK packages cannot be installed because the target has no network uplink), `od` is not installed, or the requested `--engine` or a setting the conversions use is not built into this image.
