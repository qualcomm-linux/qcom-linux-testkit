# Video_V4L2_Decode_10bit_HDR_Output_KPI

Measure the time from STREAMON to SOURCE_CHANGE on a 10-bit stream; median, min and max in a results table.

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
| `--samples` | `10` | samples |
| `--warmup` | `2` | warmup |
| `--max-ms` | `unset` | max-ms |

## Standalone usage

```
./run.sh --streams /path/clips --codec hevc
```

The result is `Video_V4L2_Decode_10bit_HDR_Output_KPI.res` in the working directory; logs are under
`results/Video_V4L2_Decode_10bit_HDR_Output_KPI/run-*`. The LAVA YAML maps each param to the same option and default.
