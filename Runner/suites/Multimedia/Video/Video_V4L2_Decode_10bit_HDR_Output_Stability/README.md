# Video_V4L2_Decode_10bit_HDR_Output_Stability

Repeat open, SOURCE_CHANGE and close on a 10-bit stream, checking each iteration and memory health.

Base and overlay build. Uses the shared client `Runner/utils/v4l2_dec_formats.py`
and `Runner/utils/lib_video_10bit.sh`. See Video_V4L2_Decode_10bit_HDR_Output
for the probe and clip pack. A clip pack without a 10-bit clip of the codec, or no
decoder node offering the codec, produces SKIP naming the missing item; a 10-bit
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
