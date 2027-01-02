# Video_V4L2_Decode_10bit_HDR_Output_Concurrency

Open N decoder instances at once on one 10-bit stream and check each reaches
SOURCE_CHANGE with the same formats and the same negotiated 10-bit format.
Every client holds its session after SOURCE_CHANGE until all N hold theirs
(bounded by `--timeout`); the console prints how many were held at once, and
fewer than N is a FAIL. The generated stream is 320x240 so that N held sessions
stay inside the decoder load limit; the suite checks session isolation at the
session capacity, not the load capacity.

Base and overlay build. Uses the shared client `Runner/utils/v4l2_dec_formats.py`
and `Runner/utils/lib_video_10bit.sh`. See Video_V4L2_Decode_10bit_HDR_Output
for the probe and clip pack. The staged clip pack holds no 10-bit stream, so for hevc without an explicit
`--clip` the suite generates a synthetic Main10 stream with
`Runner/utils/gen_hevc_main10.py` (valid VPS/SPS/PPS, filler slice, SDR colour
description, 320x240) and logs `CLIP-SOURCE generated`; it proves format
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
| `--workers` | `auto` | overlapping decoder clients, 1 to 64; `auto` opens the selected node until the driver refuses (its session limit, generic bound 64) and runs that many; an explicit value above the detected capacity SKIPs naming it |

## Standalone usage

```
./run.sh --streams /path/clips --codec hevc
```

The result is `Video_V4L2_Decode_10bit_HDR_Output_Concurrency.res` in the working directory; logs are under
`results/Video_V4L2_Decode_10bit_HDR_Output_Concurrency/run-*`. The LAVA YAML maps each param to the same option and default.
