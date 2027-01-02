# Video_V4L2_Decode_10bit_HDR_Output

Functional validation of the decoder output format negotiation for 10-bit
streams (base and overlay build). Upstream iris offers P010 and QC10C (QC10C on
UBWC platforms); the downstream msm_vidc stack of the overlay image offers
QC10C and on some boards P010. The HDR10 colorimetry check runs on hardware in
Video_V4L2_Decode_10bit_HDR_Output_Colorimetry.

`Runner/utils/v4l2_dec_formats.py` is a bundled ioctl client (no `v4l2-ctl` needed). It finds
a multi-planar M2M node that offers the codec on its OUTPUT queue, queues the
head of the clip, waits for `V4L2_EVENT_SOURCE_CHANGE`, then enumerates the
CAPTURE formats, reads the `G_FMT` format and colorimetry and selects each
offered format with `S_FMT`. The format the driver negotiates for the stream
(`G_FMT` on CAPTURE after SOURCE_CHANGE) is the 10-bit evidence: upstream iris
lists P010 and QC10C even before a stream is queued. For hevc without a staged
10-bit clip or `--clip`, a synthetic Main10 stream is generated with
`Runner/utils/gen_hevc_main10.py` (HDR10 colour description with
`--expect-hdr10 yes`) and logged as `CLIP-SOURCE generated`; it proves format
negotiation, not frame decode. Only `--streams` and `--clip` locations are
searched for staged clips.

## Verdicts

- PASS: `G_FMT` after SOURCE_CHANGE is P010 or QC10C, and each offered 10-bit
  format is accepted by `S_FMT`; with `--expect-hdr10 yes`, colorspace BT.2020
  (10), ycbcr_enc BT.2020 non-constant luminance (6) and xfer_func SMPTE ST 2084
  (7); `--expect-quant` matches; no codec-stack fault.
- FAIL: a 10-bit clip offered or negotiated only 8-bit formats, a format that
  `S_FMT` does not accept, wrong HDR colorimetry, no SOURCE_CHANGE, a kernel
  fault (the scan prints its collected, benign and counted lines).
- SKIP: no 10-bit clip for vp9/av1 (hevc is generated), `python3` missing, no node offering the codec.

V4L2 has no HLG transfer function constant, so HLG is not asserted. Frame MD5
against FFmpeg `p010le`, QC10C repeatability, HDR10 static metadata logging and
the concurrency, stability and KPI levels are not part of this suite.

## Parameters

| Option | Default | Purpose |
| --- | --- | --- |
| `--streams` | unset | Clip directory or tar archive |
| `--codec` | `hevc` | `hevc`, `vp9` or `av1` |
| `--clip` | auto | 10-bit clip name or path |
| `--node` | auto | Decoder node |
| `--expect-hdr10` | `no` | `yes` asserts HDR10 colorimetry |
| `--expect-quant` | `any` | `limited` or `full` |
| `--timeout` | `30` | SOURCE_CHANGE wait in seconds |

## Standalone usage

```
./run.sh --streams /path/clips --codec hevc --expect-hdr10 yes
```

The result is `Video_V4L2_Decode_10bit_HDR_Output.res` in the working directory;
logs are under `results/Video_V4L2_Decode_10bit_HDR_Output/run-*`. The LAVA YAML
maps each param to the same option with the same default.
