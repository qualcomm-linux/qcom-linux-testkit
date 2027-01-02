# Video_V4L2_Decode_10bit_HDR_Output_Stability

Repeat open, SOURCE_CHANGE and close on a 10-bit stream, checking the formats
and the negotiated 10-bit format of each iteration. The session capacity of the
node is probed before and after the loop; a lower capacity afterwards means
decoder instances leaked and FAILs. MemAvailable and the system resource
counters are reported, not gated.

Base and overlay build. Uses the shared client `Runner/utils/v4l2_dec_formats.py`
and `Runner/utils/lib_video_10bit.sh`. See Video_V4L2_Decode_10bit_HDR_Output
for the probe and clip pack. The staged clip pack holds no 10-bit stream, so for hevc without an explicit
`--clip` the suite generates a synthetic Main10 stream with
`Runner/utils/gen_hevc_main10.py` (valid VPS/SPS/PPS, filler slice, SDR colour
description) and logs `CLIP-SOURCE generated`; it proves format
negotiation, not frame decode. vp9/av1 without a 10-bit clip, or no
decoder node offering the codec, produce SKIP naming the missing item; a 10-bit
clip offered no P010/QC10C format fails.

## Options

| Option | Default | Purpose |
| --- | --- | --- |
| `--streams` | `/home/testkit-media/video_clips_iris.tar.gz` | streams |
| `--codec` | `hevc` | codec |
| `--clip` | `unset` | clip |
| `--node` | `unset` | node |
| `--timeout` | `30` | timeout |
| `--iterations` | `20` | iterations |
| `--duration` | `0` | duration |

## Standalone usage

```
./run.sh --streams /path/clips --codec hevc
```

The result is `Video_V4L2_Decode_10bit_HDR_Output_Stability.res` in the working directory; logs are under
`results/Video_V4L2_Decode_10bit_HDR_Output_Stability/run-*`. The LAVA YAML maps each param to the same option and default.
