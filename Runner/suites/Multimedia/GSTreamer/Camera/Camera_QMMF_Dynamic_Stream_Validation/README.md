# Camera_QMMF_Dynamic_Stream_Validation

Functional test of adding and removing video streams of the Qualcomm IM SDK camera source `qtiqmmfsrc` while the pipeline is PLAYING. `qtiqmmfsrc` creates and starts a camera stream when a `video_%u` pad is requested and linked in PLAYING, and stops and deletes it when the pad is released. A base stream runs for the whole test, and the camera must keep it flowing while it is reconfigured for the others.

## What it checks

1. The camera service is running and listening, the requested `--format` (NV12, or NV12_Q08C for UBWC) is in the `qtiqmmfsrc` source pad template, and python3 can load the GStreamer bindings.
2. Static baseline: `--base-stream` and all `--streams` in one `gst-launch-1.0` pipeline for `--hold` seconds. Every stream must deliver as requested, so a failure later is attributable to the run-time changes.
3. Run-time: `Runner/utils/gst_dynamic_pads.py` sets a pipeline with only the base stream to PLAYING. In each of `--cycles` cycles it requests one `video_%u` pad per `--streams` entry, links it to `capsfilter ! queue ! identity ! fakesink`, holds `--hold` seconds, then releases the pads in reverse order (unlink, branch to NULL, deactivate, release) and holds `--hold` seconds with the base stream alone. The pipeline then gets EOS.
4. Verdicts, from the buffer timestamps of every `identity`:
   - every pad request, link and release succeeded, the bus carried no error and the pipeline drained to EOS,
   - the base stream kept its caps, at least half of its frames over the whole run, its rate within `--fps-tolerance` percent and no gap longer than `--max-gap-ms`, across every add and remove,
   - every added stream of every cycle negotiated its requested caps and delivered at least half of its frames at its requested rate, without long gaps and with full-size buffers (3 s start-up allowed).

## Prerequisites

- Config 2/overlay image. `qtiqmmfsrc` comes from gst-plugins-imsdk-prop built with the `camera` PACKAGECONFIG, which needs camera-service. The base image has neither, so the result there is SKIP.
- The camera service unit and socket, and a camera sensor on the selected camera id, as for Camera_QMMF_MultiStream_Validation.
- python3 with the GStreamer introspection bindings (Yocto `gstreamer1.0-python`, part of `qcom-multimedia-image`; Debian/Ubuntu `python3-gst-1.0`). Streams cannot be added to a running `gst-launch-1.0` pipeline, so without them the result is SKIP.
- `queue`, `identity` and `fakesink` (GStreamer core elements).

## Run

```sh
cd Runner/suites/Multimedia/GSTreamer/Camera/Camera_QMMF_Dynamic_Stream_Validation
./run.sh
./run.sh --format NV12_Q08C --streams "1920x1080@30" --cycles 10
```

Options: `--camera ID`, `--format NV12|NV12_Q08C`, `--base-stream auto|WxH@FPS`, `--streams auto|"WxH@FPS ..."` (1 to 3), `--cycles N`, `--hold SEC` (at least 5), `--fps-tolerance PCT`, `--max-gap-ms MS`, `--server-socket PATH`, `--server-wait SEC`, `--require 0|1`, `--install 0|1`, `--out-dir DIR`.

The stream sizes follow the camera, as in the other Camera_QMMF suites. qtiqmmfsrc accepts only the width, height and frame-rate range of its `video_%u` template, which the camera service fills from the cameras it found; it is printed as `qtiqmmfsrc video range: ...`. A stream given explicitly (`--base-stream WxH@FPS`, `--streams "WxH@FPS ..."`) is used as given, and several explicit streams may share a size; one outside the range ends as SKIP (FAIL with `--require 1`) with the range in the reason, and one inside it that fails is a FAIL. A value on `auto` (the default for both) is fitted around the explicit ones with `gstreamer_qmmf_fit_streams`: the nominal base stream `1280x720@30` and added streams `1920x1080@30 640x480@30` keep their sizes when the range allows, otherwise take the largest standard size that fits and is not yet used, at most at the maximum rate. With an auto base next to explicit streams, the explicit streams keep their sizes and the base takes a size none of them uses, or shares one when every size of the range is taken. With `--streams auto` a camera too small for that many different sizes runs fewer added streams, at least one (a 640x480 camera runs `640x480@30` with `320x240@30` added); on a camera with a single size the one added stream shares the base stream size. The console prints the streams and the run length after the fit.

The `--max-gap-ms 1000` default also bounds how long the base stream may stop while the camera is reconfigured. It is provisional: adjust it only with device evidence.

## Results

`Camera_QMMF_Dynamic_Stream_Validation.res` holds PASS, FAIL or SKIP. The static pipeline log (`static.log`) and the run-time log (`dynamic.log`, with one `DYNPAD` line per pad operation) are kept under `logs_Camera_QMMF_Dynamic_Stream_Validation/`.

- FAIL: the static baseline does not deliver, a pad request, link or release fails, the bus carries an error, the client does not finish in time or does not drain to EOS, the base stream stalls or slows down while streams are added and removed, or an added stream has the wrong caps, too few frames, the wrong rate, a long gap or short buffers.
- FAIL: the camera service cannot be started or does not listen, the requested format is not offered by `qtiqmmfsrc`, or an option value is invalid.
- SKIP: an explicit `--base-stream` or `--streams` size or rate is outside the range the camera offers (FAIL with `--require 1`).
- SKIP: `qtiqmmfsrc`, the camera service unit or the python3 GStreamer bindings are not installed, or the camera stack does not apply to the board. `--require 1` turns this into FAIL.
