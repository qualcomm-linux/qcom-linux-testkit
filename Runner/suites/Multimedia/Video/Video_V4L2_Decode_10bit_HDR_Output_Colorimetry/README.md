# Video_V4L2_Decode_10bit_HDR_Output_Colorimetry

Functional validation that a V4L2 stateful decoder reports the HDR10 colour
description of a 10-bit stream on its CAPTURE queue after SOURCE_CHANGE (base
and overlay build).

Without `--clip`, the suite generates an HEVC Main10 stream with an HDR10 VUI
(`Runner/utils/gen_hevc_main10.py ... hdr10`: BT.2020 primaries, SMPTE ST 2084
transfer, BT.2020 non-constant-luminance matrix, limited range) and logs
`CLIP-SOURCE generated`. The clip pack is used only to resolve an explicit
`--clip`, because a staged 10-bit clip is not known to carry HDR10 signalling.
The bundled client `Runner/utils/v4l2_dec_formats.py` queues the stream, waits
for `V4L2_EVENT_SOURCE_CHANGE` and reads `G_FMT` on CAPTURE. iris copies the
VUI video_signal_type and colour description into the format
(iris_hfi_gen2_response.c, iris_hfi_gen1_response.c).

## Verdicts

- PASS: a 10-bit CAPTURE format (P010 or QC10C) negotiated, colorspace 10
  (BT.2020), ycbcr_enc 6 (BT.2020 non-constant luminance), xfer_func 7
  (SMPTE ST 2084), quantization as `--expect-quant`, no codec-stack fault.
- FAIL: any of these values differs (the console names the reported values),
  no SOURCE_CHANGE, a kernel fault.
- SKIP: av1 without `--clip`, `python3` missing, no node offering the codec.

VP9 is not accepted (`--codec vp9` FAILs as a parameter error): the VP9
`color_config` carries only colour space and range, with no transfer
characteristics, so a VP9 stream cannot signal SMPTE ST 2084. HEVC (VUI) and
AV1 (sequence header `color_config`) carry primaries, transfer and matrix.

HLG has no V4L2 transfer-function value and is not asserted; HDR10 static
metadata (mastering display, content light level) has no V4L2 decoder control
and is not covered.

## Parameters

| Option | Default | Purpose |
| --- | --- | --- |
| `--streams` | unset | Clip directory or tar archive to resolve `--clip` |
| `--codec` | `hevc` | `hevc` or `av1` (VP9 cannot signal HDR10) |
| `--clip` | generated | HDR10 clip name or path |
| `--node` | auto | Decoder node |
| `--expect-quant` | `limited` | `limited`, `full` or `any` |
| `--timeout` | `30` | SOURCE_CHANGE wait in seconds |

## Standalone usage

```
./run.sh
./run.sh --clip /path/hdr10_main10.h265 --expect-quant limited
```

The result is `Video_V4L2_Decode_10bit_HDR_Output_Colorimetry.res` in the working
directory; logs are under `results/Video_V4L2_Decode_10bit_HDR_Output_Colorimetry/run-*`.
The LAVA YAML maps each param to the same option with the same default.
