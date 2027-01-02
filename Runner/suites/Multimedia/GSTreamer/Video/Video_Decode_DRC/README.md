# Video_Decode_DRC

Functional validation of dynamic resolution change (DRC) in the V4L2 hardware decoders (v4l2h264dec, v4l2h265dec, v4l2vp9dec) through GStreamer (PRD FR82787).

Build requirement: base and overlay builds (V4L2 stateful decoder, GStreamer with the v4l2 plugin).

## What it checks

H.264 and HEVC streams are built on the target: one videotestsrc segment per size is encoded (v4l2h264enc/v4l2h265enc, else x264enc/x265enc), parsed to Annex-B and concatenated, so each size starts with an IDR frame and its own parameter sets. Segments are encoded at 30 fps, except H.264 sequences that need a higher level at 30 fps than the highest one the decoder lists (its level control maximum): those are encoded at the highest rate that level carries, for example 28 fps for 4096x2160 with a level 5.1 decoder, and the log says so. Sequences: 720p->2160p, 720p->4096x2160, 1080p->720p, 1080p->2160p, 1080p->4096x2160, 1080p->2160p->1080p, 4096x2160->720p->1080p, 240p(320x240)->720p->1080p, 2160p->240p, 1080p->1024x768. VP9 uses resize clips (`*resiz*.webm|ivf`) from `VIDEO_CLIP_PATH`; the sizes are not known in advance, so the hardware table must show at least two sizes with frames at each, and equal the table of the software `vp9dec` when that element exists.

Pipeline: `filesrc ! <parser> ! v4l2*dec ! identity name=cnt silent=false ! fakevideosink sync=true qos=false` (`fakesink` when `fakevideosink` is absent). gst-launch -v prints the identity caps and one line per frame; the order of sizes and frames per size are read from that log. QoS is off because `fakevideosink` enables it by default and the GStreamer video decoder base class then drops late frames, which happen after the renegotiation at a size change; with QoS off a missing frame is the decoder's. A frame-count FAIL prints the output timestamp gaps (the frames that never came out of the decoder).

Each case PASSes only with: the caps transitions equal the expected sizes in order, every segment decoded exactly `--frames` frames, the total matches, EOS reached, no ERROR/not-negotiated, and no codec driver error in the kernel log.

## Parameters

| Option | YAML param | Default |
|---|---|---|
| `--codecs` | `DRC_CODECS` | `h264,h265,vp9` |
| `--sequences` | `DRC_SEQUENCES` | `all` |
| `--frames` | `DRC_FRAMES` | `30` |
| `--stack` | `VIDEO_STACK` | `auto` |
| `--clip-path` | `VIDEO_CLIP_PATH` | empty |
| `--timeout` | `DRC_TIMEOUT` | `180` |
| `--budget` | `DRC_BUDGET` | `1500` |

## SKIP conditions

- decoder element missing (hardware decoder not registered); a broken codec driver is FAIL, not SKIP.
- a segment is larger than the width/height range the decoder or the encoder advertises, or (H.264) than the frame size of the decoder's highest level (per sequence).
- no hardware or software encoder, or the encoder refuses a size (H.264/HEVC stream cannot be built).

An encoder that does not finish a segment within `--timeout` is a FAIL (the encoder hung), with the tail of its log and the codec driver's kernel lines. A decode FAIL also prints the parser output caps (size, profile, level) and the highest level the decoder lists.
- no VP9 resize clip under `VIDEO_CLIP_PATH`.
- kernel log not readable (that check only).

## Standalone usage

```sh
cd Runner/suites/Multimedia/GSTreamer/Video/Video_Decode_DRC
./run.sh --help
./run.sh
cat Video_Decode_DRC.res
```

No LAVA, network or controller is needed. Evidence (streams, gst-launch logs, kernel log extracts) is kept under `results/Video_Decode_DRC/`. The result file holds `Video_Decode_DRC PASS|FAIL|SKIP`; the script always exits 0.

## Runtime budget

The default run is 2 codecs x 10 sequences. Each case builds up to three
segments and decodes once, so a board without a hardware encoder (software
x265) can need many minutes. `--budget` (default 1500 s, under the LAVA
definition limit) stops starting new cases once used up and records each case
left as SKIP with its name, so the job ends with a verdict instead of a
timeout. Select fewer `--sequences` or raise `--budget` for a full run.
VP9 needs resize clips under `VIDEO_CLIP_PATH` (empty by default, as in the
sibling Video suites); without them the VP9 case SKIPs and says so.

## Image applicability

The codec driver behind the GStreamer `v4l2*dec` elements depends on the image, from meta-qcom packaging:

| Image | Packaging | V4L2 codec driver |
| --- | --- | --- |
| base, `qcom-multimedia-image` | meta-qcom-distro `recipes-products/images/qcom-multimedia-image.bb` (`require qcom-console-image.bb`), no video module package | in-kernel `qcom-iris` (linux-qcom), `venus` on qrb2210 |
| overlay, `qcom-multimedia-proprietary-image` | `qcom-multimedia-proprietary-image.bb` (`require qcom-multimedia-image.bb`, `CORE_IMAGE_BASE_INSTALL += iris-video-dlkm`), meta-qcom `recipes-kernel/iris-video-module/iris-video-dlkm_1.0.29.bb` | out-of-tree `iris_vidc` on qcm6490, qcs9100, qcs8300 and glymur (`ALTERNATIVE_PRIORITY_${PN}-bl-vidc:<machine> = "50"` blacklists the in-kernel driver), in-kernel `qcom-iris` on every other machine (`-bl-vidc` priority 150) |

Both images ship a codec driver, so the suite applies to both, and LAVA runs it on `image_type=both`. Both images install `gstreamer1.0-plugins-good` (`v4l2h264dec`, `v4l2h265dec`, `v4l2vp9dec`) and `gstreamer1.0-plugins-bad` (`fakevideosink`) through `qcom-multimedia-image.bb` `CORE_IMAGE_BASE_INSTALL`. The debug and RT images are not part of the multimedia validation matrix.
