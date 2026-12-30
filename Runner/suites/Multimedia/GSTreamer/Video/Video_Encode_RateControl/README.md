# Video_Encode_RateControl

Functional validation of V4L2 H.264/H.265 encoder rate control: CBR and VBR (and MBR where the encoder exposes a maximum-bitrate menu entry) from a moving videotestsrc, checking frame count, average bitrate and 1 s windows. Config 2/overlay image only (iris-video-dlkm is shipped by the overlay image); MBR cases need an encoder MBR menu entry.

## What it checks

Each case encodes `videotestsrc pattern=snow` (NV12, full-frame noise so the encoder is bit-starved and rate control engages; the pattern is fixed) through `v4l2h264enc` or
`v4l2h265enc` with `extra-controls` `video_bitrate_mode`, `video_bitrate` and
`video_gop_size`; profile and level are requested as downstream caps. The
access-unit sizes and key-frame flags come from an `identity silent=false`
element (`gst-launch-1.0 -v`), so no ffprobe is required.

- frame count equals fps x duration (frame loss or duplication FAILs)
- CBR: average bitrate within `--cbr-tol` percent of the target
- VBR: average bitrate at most target + `--vbr-tol` percent
- MBR: every complete 1 s window at most the maximum + `--mbr-tol` percent
- profile and level as parsed from the stream equal the request
- GOP: first access unit is a key frame, at least frames/GOP key frames, no key-to-key gap above GOP
- codec-driver kernel faults in the test window (iris/venus/vidc/v4l2) FAIL, with the fault blocks printed
- `--verify on`: decode-back luma PSNR through FFmpeg (needs ffmpeg)

Case spec: `codec:res:fps:cbr|vbr|mbr:bitrate[:HP|MP|LP[:level[:gop]]]`.
Resolutions: qcif qvga cif hvga vga wvga fwvga d1 720p 1080p 1440p uhd 4k or `WxH`.
The default duration is 10 s to stay inside the CI budget; use `--duration 60` for the full row.

## SKIP conditions

encoder element not registered; `gst-launch-1.0` missing; MBR requested but
`video_bitrate_mode` has no maximum-bitrate menu entry (or `v4l2-ctl` is absent, so
the menu cannot be read); frame size above the encoder's `--list-framesizes` maximum.
A present encoder that misbehaves FAILs.

## Standalone usage

```
cd Runner/suites/Multimedia/GSTreamer/Video/Video_Encode_RateControl
./run.sh [options]      # verdict in Video_Encode_RateControl.res, evidence under logs/ and results/
```

| option | YAML param | default |
|---|---|---|
| `--cases` | `VRC_CASES` | `h264:vga:30:cbr:2000000:HP,h264:vga:30:vbr:2000000:HP,h265:vga:30:cbr:2000000,h265:vga:30:vbr:2000000,h264:720p:30:cbr:4000000:MP,h264:vga:30:mbr:2000000:HP` |
| `--duration` | `VRC_DURATION` | `10` |
| `--cbr-tol` | `VRC_CBR_TOL_PCT` | `10` |
| `--vbr-tol` | `VRC_VBR_TOL_PCT` | `20` |
| `--mbr-tol` | `VRC_MBR_TOL_PCT` | `0` |
| `--verify` | `VIDEO_VERIFY` | `off` |

Needs `gst-launch-1.0`, `gst-inspect-1.0`, `timeout`; `v4l2-ctl` is used to find the encoder
node, the menu entries and the size limits. Build: base or overlay image; MBR needs the
overlay encoder. Shared logic: `Runner/utils/lib_video_ratecontrol.sh`.

The default tolerances (CBR 10%, VBR upper bound 20%, MBR 0% per 1 s window) are provisional: they follow the case specification and have no cross-board LAVA data yet. Every case prints the measured average and the largest 1 s window next to the target.
