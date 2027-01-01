# IMSDK_VComposer_Layout_Validation

Functional test of qtivcomposer layout. Two to four inputs with different static patterns are scaled with the dimensions pad property and placed in a 2x2 grid offset from the top-left corner with the position pad property. The output size must be extrapolated from the layout, which differs from the input size, and every frame must match a software reference whose inputs are scaled with a bilinear filter, with the first two inputs swapped as the negative control.

## What it checks

1. A software reference and a negative control frame are made with `videoscale method=bilinear`, which scales like the GPU texture sampling, and `compositor`. The control has inputs 0 and 1 in each other's cell.
2. `qtivcomposer` composes `--inputs` 30 fps `videotestsrc` inputs (smpte-rp-219, gradient, smpte, blue), each scaled to half its size with `sink_N::dimensions` and placed with `sink_N::position` in a 2x2 grid that starts at 16,16. The patterns have large features only, a fine pattern such as a checkerboard would depend on the scaling filter more than on the layout.
3. The output caps set no size, so `qtivcomposer` must extrapolate it from the largest position plus dimensions: (`--width` + 16) x (`--height` + 16), or (`--width` + 16) x (`--height`/2 + 16) for two inputs. This differs from the input size, so an output sized like an input fails.
4. Every run must reach EOS and write exactly `--frames` frames whose first and last frames match the reference and are closer to it than to the control.

## Prerequisites

- `qtivcomposer` (Yocto `qcom-multimedia-image`, gst-plugins-imsdk-oss. Debian/Ubuntu `gstreamer1.0-plugins-qimsdk-oss`, installed through the package provider unless `--install 0`). Base and overlay builds.
- `videotestsrc`, `videoscale`, `compositor` and `videoconvert` (gst-plugins-base) for the software reference, `cmp` or `od` for the frame comparison.
- No display or camera is needed.

## Run

```sh
cd Runner/suites/Multimedia/GSTreamer/IMSDK/IMSDK_VComposer_Layout_Validation
./run.sh
./run.sh --formats NV12 --width 640 --height 480
```

Options: `--inputs ...`, `--formats "f1 f2"`, `--width N`, `--height N` (multiples of 16), `--frames N`, `--max-mad N`, `--engine NAME`, `--timeout SEC`, `--require 0|1`, `--install 0|1`, `--out-dir DIR`.

The default `--max-mad 8` is provisional, as for the qtivtransform suites: it accepts scaler and blending rounding and rejects a wrong layer, colour or blend. Adjust it only with device evidence.

## Results

`IMSDK_VComposer_Layout_Validation.res` holds PASS, FAIL or SKIP. Pipeline logs are kept under `logs_IMSDK_VComposer_Layout_Validation/`, with the raw frames of failed cases.

- FAIL: the pipeline fails or hangs, the output size does not follow the layout, the frame count is wrong or the content does not match the layout, the software reference cannot tell the expected output from the control, an option value is invalid, `qtivcomposer` is missing with `--require 1`, installing the IMSDK packages on Debian/Ubuntu fails while the network is up, or `gst-inspect-1.0` of an element failed or hangs while loading.
- SKIP: `qtivcomposer` or a reference element is not installed (on Debian/Ubuntu also when the IMSDK packages cannot be installed because the target has no network uplink), neither `cmp` nor `od` is installed, or the requested `--engine` is not built into this image.
