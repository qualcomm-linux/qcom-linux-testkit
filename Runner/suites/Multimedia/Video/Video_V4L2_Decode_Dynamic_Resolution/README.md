# Video_V4L2_Decode_Dynamic_Resolution

Level: functional. Build: base and overlay image. Driver-level dynamic resolution change without closing the decoder instance.

Cases: for each codec (h264, hevc) and scenario (`ladder` 1920x1080 -> 1280x720 -> 3840x2160 -> 640x480, `shrink`
1920x1080 -> 1920x1072 -> 1920x1080) one record. Optional `--vp9-clip` IVF with a resize vector (for example
vp90-2-21-resize_inter_*): `--vp9-expect-changes N` resolution changes must raise events and all frames must decode.
Parameters: DEV, CODECS, SCENARIOS (ladder shrink; also tenchange, small), SEG_FRAMES (10), TIMEOUT (20 s), VP9_CLIP, VP9_EXPECT_CHANGES, REQUIRE.

## Standalone usage

Copy `run.sh` with `Runner/utils` (functestlib.sh, lib_video.sh, lib_video_drc.sh, v4l2_drc_client.py)
to the target, or run from a checkout. No LAVA, network or controller is needed; the verdict is
written to `Video_V4L2_Decode_Dynamic_Resolution.res` and evidence to `results/`.

```sh
./run.sh [--dev /dev/videoN] [--codecs "h264 hevc"] [--scenarios "ladder shrink"] [--seg-frames N] [--timeout S] [--vp9-clip IVF] [--vp9-expect-changes N] [--require 0|1]
```

## SKIP reasons

Each reason is printed on the console and repeated on the final verdict line.
- no `/dev/video*` node (video driver not bound) or `python3` missing;
- no stateful MPLANE decoder node enumerating the codec on OUTPUT (`VIDIOC_ENUM_FMT`);
- no GStreamer HW encoder (`v4l2h264enc` / `v4l2h265enc`) or `gst-launch-1.0`, so the stream cannot be built on target;
- a segment exceeds the frame-size cap from `VIDIOC_ENUM_FRAMESIZES` (for example 3840x2160 on a 1080p-limited decoder);
- the largest access unit does not fit the decoder OUTPUT buffer.
With `--require 1` the absent-provider SKIPs become FAIL, per selected codec: a codec without its decoder node or HW encoder FAILs even when another codec passed. A video driver node that exists but cannot be opened (for example a firmware boot failure in the driver's open) is a FAIL in every suite, not a missing decoder. A present decoder that misbehaves always FAILs.

## How the stream is built and checked

Segments are encoded on target with `videotestsrc` and the HW encoder as Annex-B access-unit streams and
concatenated. `Runner/utils/v4l2_drc_client.py` decodes the concatenation in ONE decoder instance (events,
`VIDIOC_G_FMT` after every change, capture queue STREAMOFF/REQBUFS/STREAMON), then decodes every segment alone
in a fresh instance as the reference. A segment passes when its capture format matches the stream size
(the compose rectangle from `VIDIOC_G_SELECTION` equals the stream size; the coded size is aligned up by the
decoder, for example 320x240 -> 384x256), its frame count equals the access units and the reference,
and the MD5 of the visible NV12 area (padding excluded) equals the reference MD5. The capture queue is set to
linear NV12 after each change; a decoder that only offers a compressed (UBWC) format SKIPs because such output
cannot be compared byte by byte (the iris decoder offers linear NV12/NM12 on capture, so this SKIP is expected only on images whose decoder lacks it; it stays a SKIP with REQUIRE=1, like the access-unit size and frame-size cap SKIPs, unless no decode passed). Without a compose rectangle the size check allows up to 64 extra columns and 32 extra lines and the console prints a WARN that the MD5 includes padding. The drain (`VIDIOC_DECODER_CMD` stop) is issued after the last source change. Exactly one SOURCE_CHANGE(resolution) event per segment is required.
FAIL: missing or extra event, wrong format, frame/MD5 mismatch, hang (no progress for `--timeout`), ioctl error,
new video driver kernel error. Raw tables, MD5s and timings are printed to the console and kept in `results/`.
