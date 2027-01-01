# Video_V4L2_Decode_Dynamic_Resolution_KPI

Level: kpi. Build: base and overlay image. Cost of a resolution change in a playing decoder.

Workload: HW-encoded videotestsrc (ball, NV12, 30 fps), one decoder instance. SCENARIO auto (default) runs the ladder (up to 3840x2160) when the decoder frame-size cap from VIDIOC_ENUM_FRAMESIZES allows it, else tenchange, else small (both within 1280x720); the selection and cap are printed. A named scenario that exceeds the cap is a SKIP. Metrics per change: capture reconfiguration time
(STREAMOFF to STREAMON, excluding old-frame drain) in ms and change-to-first-frame latency (event to first frame of the new size, includes drain) in ms,
plus decode fps (first to last decoded frame; drain and setup excluded, segment reconfigurations included). WARMUP runs are discarded, SAMPLES runs reported as median/min/max in the console and in `results/.../kpi.csv` and `kpi_summary.csv`.
Every sample must verify (events, MD5); otherwise the measurement is invalid and FAILs. Goals are optional: MAX_FIRST_FRAME_MS (median) and MIN_FPS (median).
Parameters: DEV, CODEC, SCENARIO (auto), SAMPLES (5), WARMUP (1), SEG_FRAMES (30), TIMEOUT (30 s), MAX_FIRST_FRAME_MS, MIN_FPS, REQUIRE.

## Standalone usage

Copy `run.sh` with `Runner/utils` (functestlib.sh, lib_video.sh, lib_video_drc.sh, v4l2_drc_client.py)
to the target, or run from a checkout. No LAVA, network or controller is needed; the verdict is
written to `Video_V4L2_Decode_Dynamic_Resolution_KPI.res` and evidence to `results/`.

```sh
./run.sh [--dev /dev/videoN] [--codec h264|hevc] [--scenario NAME] [--samples N] [--warmup N] [--seg-frames N] [--timeout S] [--max-first-frame-ms N] [--min-fps N] [--require 0|1]
```

## SKIP reasons

Each reason is printed on the console and repeated on the final verdict line.
- no `/dev/video*` node (video driver not bound) or `python3` missing;
- no stateful MPLANE decoder node enumerating the codec on OUTPUT (`VIDIOC_ENUM_FMT`);
- no GStreamer HW encoder (`v4l2h264enc` / `v4l2h265enc`) or `gst-launch-1.0`, so the stream cannot be built on target;
- a segment exceeds the frame-size cap from `VIDIOC_ENUM_FRAMESIZES` (for example 3840x2160 on a 1080p-limited decoder);
- the largest access unit does not fit the decoder OUTPUT buffer.
With `--require 1` the absent-provider SKIPs become FAIL. A present decoder that misbehaves always FAILs, and so does a video driver node that exists but cannot be opened (for example a firmware boot failure in the driver's open).

## How the stream is built and checked

Segments are encoded on target with `videotestsrc` and the HW encoder as Annex-B access-unit streams and
concatenated. `Runner/utils/v4l2_drc_client.py` decodes the concatenation in ONE decoder instance (events,
`VIDIOC_G_FMT` after every change, capture queue STREAMOFF/REQBUFS/STREAMON), then decodes every segment alone
in a fresh instance as the reference. A segment passes when its capture format matches the stream size
(the compose rectangle from `VIDIOC_G_SELECTION` equals the stream size; the coded size is aligned up by the
decoder, for example 320x240 -> 384x256), its frame count equals the access units and the reference,
and the MD5 of the visible NV12 area (padding excluded) equals the reference MD5. The capture queue is set to
linear NV12 after each change; a decoder that only offers a compressed (UBWC) format SKIPs because such output
cannot be compared byte by byte. The drain (`VIDIOC_DECODER_CMD` stop) is issued after the last source change. Exactly one SOURCE_CHANGE(resolution) event per segment is required.
FAIL: missing or extra event, wrong format, frame/MD5 mismatch, hang (no progress for `--timeout`), ioctl error.
This KPI suite runs no kernel-log scan; the functional, Concurrency and Stability suites do. Raw tables, MD5s and timings are printed to the console and kept in `results/`.
