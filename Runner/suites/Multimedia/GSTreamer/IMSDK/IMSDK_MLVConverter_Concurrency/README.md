# IMSDK_MLVConverter_Concurrency

Concurrency test of qtimlvconverter. Several conversion pipelines run at the same time in separate processes, each a different conversion (an NCHW reverse layout, a centred disposition, a FLOAT32 normalization, a non-cumulative batch) of a live 30 fps source. Every instance must overlap the others, finish, write one tensor per frame and keep the exactly known tensor values in its first, middle and last tensor, and the kernel log must stay free of GPU and dma-buf faults.

## What it checks

1. `--instances` pipelines (default 4) start together, instance or iteration i runs conversion (i-1) mod 4 of a 0x2080C0 solid colour: `layout` (320x240 RGBA to UINT8 NCHW `<<1,3,192,256>>` with `subpixel-layout=reverse`, planes B G R 192 128 32), `disposition` (a 160x160 square with white bars to 320x160, to UINT8 `<<1,224,224,3>>` with `image-disposition=centre`, the image in rows 56 to 167 and zero elsewhere), `normalize` (320x240 to FLOAT32 `<<1,192,256,3>>` with mean 0.5 and sigma 2, values (x / 255 - 0.5) * 2) and `batch` (320x240 to UINT8 `<<2,96,128,3>>` in `image-batch-non-cumulative` mode, slot 0 the colour, slot 1 zero).
2. Every instance must finish and write exactly `--frames` tensors of the expected size. Tensors 0, `--frames`/2 and the last are read in full and every value must be within `--tolerance` of its expected value, except 2 pixels at the inner image edges of the disposition case, where scaling blends the colours.
3. All instances must have run together for at least half of the stream time, otherwise the result is SKIP with the start and end times, because nothing concurrent was tested.
4. The kernel log of the run window must hold no GPU or dma-buf fault.

## Prerequisites

- `qtimlvconverter` (Yocto `qcom-multimedia-image`, gst-plugins-imsdk-oss with the `ml` package config. Debian/Ubuntu `gstreamer1.0-plugins-qimsdk-oss`, installed through the package provider unless `--install 0`). Base and overlay builds.
- `videotestsrc` (gst-plugins-base), `videobox` (gst-plugins-good) and `od` (coreutils or BusyBox).
- `qtimlvconverter` with `subpixel-layout` reverse, `image-disposition` centre, `mode` image-batch-non-cumulative and the `mean` and `sigma` properties, otherwise SKIP.
- No display, camera or model is needed.

## Run

```sh
cd Runner/suites/Multimedia/GSTreamer/IMSDK/IMSDK_MLVConverter_Concurrency
./run.sh
./run.sh --instances 8 --frames 300 --engine gles
```

Options: `--instances N`, `--frames N`, `--tolerance N`, `--engine NAME`, `--timeout SEC`, `--require 0|1`, `--install 0|1`, `--out-dir DIR`.

The functional suites prove each conversion alone. This test proves they stay correct when several run at the same time on the same engine. Root is needed to read the kernel log, otherwise that check is skipped with a warning. The default `--tolerance 6` is provisional.

## Results

`IMSDK_MLVConverter_Concurrency.res` holds PASS, FAIL or SKIP. Pipeline logs are kept under `logs_IMSDK_MLVConverter_Concurrency/`, with the tensor files of failed cases.

- FAIL: an instance fails or hangs, writes a different number of tensors than frames, a checked tensor holds wrong values, a GPU or dma-buf fault is logged, an option value is invalid, `qtimlvconverter` is missing with `--require 1`, installing the IMSDK packages on Debian/Ubuntu fails while the network is up, or `gst-inspect-1.0` of an element failed or hangs while loading.
- SKIP: `qtimlvconverter` or a reference element is not installed (on Debian/Ubuntu also when the IMSDK packages cannot be installed because the target has no network uplink), `od` is not installed, the requested `--engine` or a setting the conversions use is not built into this image, or the instances did not overlap.
