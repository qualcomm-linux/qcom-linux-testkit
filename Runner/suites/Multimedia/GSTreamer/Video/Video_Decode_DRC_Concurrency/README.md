# Video_Decode_DRC_Concurrency

Concurrency validation of DRC: several overlapping decode sessions on the hardware decoders (PRD FR82787).

Build requirement: base and overlay builds (V4L2 stateful decoder, GStreamer with the v4l2 plugin).

## What it checks

`--sessions` (2 to 8, default `auto`) gst-launch decodes start together and are waited for individually; sessions alternate between `--seq-a` and `--seq-b` (default `1080p_720p` and `720p_2160p`; on a target whose decoder or encoder stops below 2160p the default `--seq-b` becomes `240p_720p_1080p`, logged with the limit that ruled it out) and rotate through the codecs that have a decoder. Round one runs idle, round two under `--load-workers` CPU burners (0 disables it). Every session is judged on its own log: ordered caps transitions, exact frames per segment, EOS, no error. A session that fails because the decoder refuses a second instance is a FAIL: the codec driver is expected to accept concurrent sessions. The kernel log is checked at the end.

With `--sessions auto` the session count is read from the DUT: the iris driver answers `VIDIOC_ENUM_FRAMEINTERVALS` on its encoder node with the core macroblock-rate budget divided by the frame size (`max_core_mbps / mbpf`), which decode and encode sessions share. The largest size of the two sequences gives that frame rate, and the sessions are that rate over the 30 fps pace, at most 8 (a generic bound, logged). Each `v4l2-ctl --list-frameintervals` query and the derived count are printed. When no node reports a rate (no `v4l2-ctl`, or a driver without the answer) 2 sessions run, logged as such; a core that admits fewer than 2 sessions at that size is a SKIP naming the reported rate. `--load-workers auto` starts one CPU burner per online CPU.

Sessions are paced at 30 fps, started together on a barrier file and each records its start and end (uptime centiseconds). A round FAILs, with the intervals on the console, when the sessions share no common instant, since then concurrent DRC was not exercised.

## Parameters

| Option | YAML param | Default |
|---|---|---|
| `--codecs` | `DRC_CODECS` | `h264,h265` |
| `--sessions` | `DRC_SESSIONS` | `auto` |
| `--frames` | `DRC_FRAMES` | `30` |
| `--stack` | `VIDEO_STACK` | `auto` |
| `--load-workers` | `DRC_LOAD_WORKERS` | `auto` |
| `--timeout` | `DRC_TIMEOUT` | `240` |

## SKIP conditions

- no decoder for any selected codec, no encoder to build a stream, or a segment above the decoder size range.

## Standalone usage

```sh
cd Runner/suites/Multimedia/GSTreamer/Video/Video_Decode_DRC_Concurrency
./run.sh --help
./run.sh
cat Video_Decode_DRC_Concurrency.res
```

No LAVA, network or controller is needed. Evidence (streams, gst-launch logs, kernel log extracts) is kept under `results/Video_Decode_DRC_Concurrency/`. The result file holds `Video_Decode_DRC_Concurrency PASS|FAIL|SKIP`; the script always exits 0.

## Image applicability

The codec driver behind the GStreamer `v4l2*dec` elements depends on the image, from meta-qcom packaging:

| Image | Packaging | V4L2 codec driver |
| --- | --- | --- |
| base, `qcom-multimedia-image` | meta-qcom-distro `recipes-products/images/qcom-multimedia-image.bb` (`require qcom-console-image.bb`), no video module package | in-kernel `qcom-iris` (linux-qcom), `venus` on qrb2210 |
| overlay, `qcom-multimedia-proprietary-image` | `qcom-multimedia-proprietary-image.bb` (`require qcom-multimedia-image.bb`, `CORE_IMAGE_BASE_INSTALL += iris-video-dlkm`), meta-qcom `recipes-kernel/iris-video-module/iris-video-dlkm_1.0.29.bb` | out-of-tree `iris_vidc` on qcm6490, qcs9100, qcs8300 and glymur (`ALTERNATIVE_PRIORITY_${PN}-bl-vidc:<machine> = "50"` blacklists the in-kernel driver), in-kernel `qcom-iris` on every other machine (`-bl-vidc` priority 150) |

Both images ship a codec driver, so the suite applies to both, and LAVA runs it on `image_type=both`. Both images install `gstreamer1.0-plugins-good` (`v4l2h264dec`, `v4l2h265dec`, `v4l2vp9dec`) and `gstreamer1.0-plugins-bad` (`fakevideosink`) through `qcom-multimedia-image.bb` `CORE_IMAGE_BASE_INSTALL`. The debug and RT images are not part of the multimedia validation matrix.
