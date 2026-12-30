# IMSDK_MetaMux_Sync_Validation

Functional test of the sync mode of the Qualcomm IM SDK metadata muxer `qtimetamux`: metadata is matched to frames by timestamp and kept until it is updated.

## What it checks

A 9-frame stream at 30 fps gets metadata entries stamped with the timestamps of frames 0, 3 and 6, and a stale entry stamped 10 ms after frame 3. With `mode=sync`:

1. Frames 0, 3 and 6 carry the entry with their timestamp (the muxer matches within 1 ms).
2. Frames 1-2, 4-5 and 7-8 carry the boxes of the last matched entry: the metadata stays until the next entry.
3. The stale entry is older than frame 4 and is dropped, so it never shows up.
4. Every extractor line carries the frame timestamp.

`--latency-ms` gives a frame time to wait for its metadata beyond its due time, so a slow start of the metadata stream does not leave frame 0 without its entry.

## Prerequisites

- `qtimetamux` and `qtimlmetaextractor` (Yocto `qcom-multimedia-image`, gst-plugins-imsdk-oss. Debian/Ubuntu `gstreamer1.0-plugins-qimsdk-oss`, installed through the package provider unless `--install 0`). Base and overlay builds.
- `videotestsrc`, `filesrc` and `filesink` (GStreamer core and gst-plugins-base).
- No display, camera or model is needed.

## Run

```sh
cd Runner/suites/Multimedia/GSTreamer/IMSDK/IMSDK_MetaMux_Sync_Validation
./run.sh
./run.sh --cases "1280x720:NV12" --latency-ms 2000
```

Options: `--cases "WxH:FORMAT ..."`, `--latency-ms N`, `--timeout SEC`, `--require 0|1`, `--install 0|1`, `--out-dir DIR` (no spaces). `./run.sh --help` lists the syntax and defaults.

## Results

`IMSDK_MetaMux_Sync_Validation.res` holds PASS, FAIL or SKIP. The metadata input, the extractor output and the pipeline logs are kept under `logs_IMSDK_MetaMux_Sync_Validation/`.

- FAIL: a pipeline fails or hangs, a frame carries the boxes of another entry or of the stale entry, loses the last matched entry, or carries another timestamp, an option value is invalid, an element is missing with `--require 1`, installing the IMSDK packages on Debian/Ubuntu fails while the network is up, or `gst-inspect-1.0` of an element failed or hangs while loading.
- SKIP: an element the test needs is not installed (on Debian/Ubuntu also when the IMSDK packages cannot be installed because the target has no network uplink).
