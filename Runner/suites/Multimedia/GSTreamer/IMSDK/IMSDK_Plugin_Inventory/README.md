# IMSDK_Plugin_Inventory

Smoke test of the Qualcomm IM SDK (qimsdk) GStreamer plugin set.

## What it checks

For every element the image is built to ship:

- the element is registered (`gst-inspect-1.0 <element>` completes within the probe bound),
- no IMSDK plugin file is blacklisted (`gst-inspect-1.0 -b`), which happens when the shared object exists but a dependency is missing,
- the registered plugin file exists,
- every pad template lists capabilities, and the raw formats per direction are logged,
- the properties the IMSDK feature tests set are present (for example `rotate`, `crop` and `engine` on `qtivtransform`, `delegate` on `qtimltflite`, `module` on `qtimlpostprocess`), and enum settings such as the converter engines, TFLite delegates and post-processing modules are listed in the log.

Expected element sets follow the packaging:

| Packaging | Config 1 / base | Config 2 / overlay adds |
|---|---|---|
| Yocto (meta-qcom `gst-plugins-imsdk-oss`, `-prop`) | video transform/composer/overlay/split, batch, stream demux, RTSP bin, socket, URI decode bin, video template, beamforming, metamux, metatransform, ML audio/video converters, ML demux, meta parser/extractor, post-process, object tracker, restricted zone, TFLite, TFLite video bin, message broker, Redis sink | `qtiqmmfsrc`, `qtijpegenc`, `qtimlqnn`, `qtimlsnpe`, `qtimlqairt`, `qtismartvencbin` and their `qtimlvideo{qnn,snpe,qairt}bin` |
| Debian/Ubuntu (`pkg-qimsdk`) | the same without TFLite, ML bins and beamforming | `qtiqmmfsrc`, `qtismartvencbin`, and on Ubuntu the ML inference elements the installed full set depends on |

On Debian/Ubuntu `--config config2` expects the full `gstreamer1.0-plugins-qimsdk` set. On Ubuntu resolute, from 2.1.0-0qcom2, that package also depends on `gstreamer1.0-plugins-qimsdk-ml{tflite,snpe,qnn,qairt}`, so the test also expects `qtimltflite`, `qtimlsnpe`, `qtimlqnn` and `qtimlqairt`. It reads them from the installed package's dependencies, and the console logs them. The Debian packages ship no ML inference plugin.

On Debian/Ubuntu the installed pkg-qimsdk release decides which of these it ships (for example `qtistreamdemux` arrived in 2.0.3). The test logs the installed `gstreamer1.0-plugins-qimsdk-oss` release. Only an element that first ships in a newer release than the installed one is logged as a warning instead of failed; every other missing element is a FAIL.

`qtimlonnx` and `qtimlvideoonnxbin` are optional on Yocto and checked only when the build has them. Each ML video bin creates its inference element when it is constructed, so it is expected only where that element is: on a Config 1 image the QNN, SNPE and QAIRT bins are installed but do not load, and the test logs that as a warning. Config 2 is detected from the QNN TFLite delegate and HTP runtime, the same way as the TFLite benchmark suites, or selected with `--config`.

## Prerequisites

- `gst-inspect-1.0` (gstreamer1.0-tools).
- Yocto: `qcom-multimedia-image` (base) or `qcom-multimedia-proprietary-image` (overlay).
- Debian/Ubuntu: when the IMSDK plugins or `gst-inspect-1.0` are missing, the test installs `gstreamer1.0-plugins-qimsdk-oss` with `gstreamer1.0-tools` (or the full set for `--config config2`) through the package provider. `--install 0` disables that. APT verifies repository signatures and TLS certificates against the clock, so the test first seeds an implausible clock (`ensure_reasonable_clock`) and waits up to 90 s for NTP (`wait_for_time_sync`) before installing.
- CentOS Stream: IM SDK is not packaged for it (qualcomm-linux/pkg-qimsdk has Debian and Ubuntu branches only, and the rpm-images kiwi image lists no IMSDK package), so the test reports SKIP there.

## Run

```sh
cd Runner/suites/Multimedia/GSTreamer/IMSDK/IMSDK_Plugin_Inventory
./run.sh                       # auto-detect configuration and packaging
./run.sh --config config2      # overlay image, also require the proprietary plugins
./run.sh --elements "qtivtransform qtivcomposer"
```

Options: `--config auto|config1|config2`, `--packaging auto|yocto|deb`, `--elements LIST`, `--require 0|1` (FAIL instead of SKIP when no IMSDK plugin is installed), `--install 0|1`, `--probe-timeout SEC`, `--out-dir DIR`.

## Results

`IMSDK_Plugin_Inventory.res` holds PASS, FAIL or SKIP. The `gst-inspect-1.0` output of every element is kept under `logs_IMSDK_Plugin_Inventory/inspect/`.

- FAIL: an expected element is missing, hangs while loading, is blacklisted, has no usable pad templates or lacks a required property.
- When the plugin registry scan does not complete, the console names the plugin file the GStreamer plugin scanner never answered for (and how many were queued behind it), the last plugin loading steps and the kernel messages logged meanwhile. It also prints the state, wait channel, `/dev` file descriptors and kernel stack of every GStreamer process left after the bound and of every task waiting in a `qcom_scm` call, and every task in uninterruptible sleep with its kernel stack, so the console names the blocking kernel call.
- SKIP: GStreamer tools or the whole IMSDK plugin set are not installed (on Debian/Ubuntu also when they cannot be installed because the target has no network uplink). `--require 1` turns these into FAIL. Config 2 requested on a Yocto image without the overlay runtime is always a SKIP.
- A missing property FAIL also prints the property names the element lists and its `gst-inspect-1.0` stderr, which is kept apart from the parsed output.
