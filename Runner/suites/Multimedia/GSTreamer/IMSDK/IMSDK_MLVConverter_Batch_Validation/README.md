# IMSDK_MLVConverter_Batch_Validation

Functional test of the qtimlvconverter batch modes. A sequence of red, green, blue and white frames is converted to a UINT8 tensor of batch size N. In image-batch-cumulative mode every tensor must hold N consecutive frames in arrival order. In image-batch-non-cumulative mode every frame must be converted at once into slot 0 of its own tensor, with the other slots zero.

## What it checks

1. `concat` plays `--frames` single-frame `videotestsrc` sources of 320x240 RGBA in the order red, green, blue, white, repeated, into `qtimlvconverter mode=<mode>` with tensor `<<N,96,128,3>>`, N = `--batch`.
2. image-batch-cumulative: `--frames` / N tensors, and slot s of tensor k must hold frame k x N + s.
3. image-batch-non-cumulative: `--frames` tensors, slot 0 of tensor k must hold frame k and the other slots must be zero.
4. Every value of every slot must be within `--tolerance` of its frame colour. The ROI modes need detection metadata and are not covered.

## Prerequisites

- `qtimlvconverter` (Yocto `qcom-multimedia-image`, gst-plugins-imsdk-oss with the `ml` package config. Debian/Ubuntu `gstreamer1.0-plugins-qimsdk-oss`, installed through the package provider unless `--install 0`). Base and overlay builds.
- `concat` (GStreamer core), `videotestsrc` (gst-plugins-base) and `od` (coreutils or BusyBox).
- No display, camera or model is needed.

## Run

```sh
cd Runner/suites/Multimedia/GSTreamer/IMSDK/IMSDK_MLVConverter_Batch_Validation
./run.sh
./run.sh --modes image-batch-cumulative --batch 2 --frames 6
```

Options: `--modes "m1 m2"`, `--batch N`, `--frames N`, `--width N`, `--height N`, `--tensor-width N`, `--tensor-height N`, `--tolerance N`, `--engine NAME`, `--timeout SEC`, `--require 0|1`, `--install 0|1`, `--out-dir DIR`.

The default `--tolerance 6` is provisional, the frame colours differ by 255 in at least one channel.

## Results

`IMSDK_MLVConverter_Batch_Validation.res` holds PASS, FAIL or SKIP. Pipeline logs are kept under `logs_IMSDK_MLVConverter_Batch_Validation/`, with the tensor files of failed cases.

- FAIL: the pipeline fails or hangs, a slot holds the wrong frame or is not zero, the tensor count is wrong, an option value is invalid, `qtimlvconverter` is missing with `--require 1`, installing the IMSDK packages on Debian/Ubuntu fails while the network is up, or `gst-inspect-1.0` of an element failed or hangs while loading.
- SKIP: `qtimlvconverter` or a reference element is not installed (on Debian/Ubuntu also when the IMSDK packages cannot be installed because the target has no network uplink), `od` is not installed, the requested `--engine` or a `mode` value is not built into this image.
