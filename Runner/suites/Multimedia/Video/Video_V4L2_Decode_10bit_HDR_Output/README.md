# Video_V4L2_Decode_10bit_HDR_Output

Functional validation of the decoder output format negotiation for 10-bit
streams (base and overlay build; QC10C needs the overlay downstream stack).

`Runner/utils/v4l2_dec_formats.py` is a bundled ioctl client (no `v4l2-ctl` needed). It finds
a multi-planar M2M node that offers the codec on its OUTPUT queue, queues the
head of the clip, waits for `V4L2_EVENT_SOURCE_CHANGE`, then enumerates the
CAPTURE formats, reads `G_FMT` colorimetry and selects each offered format with
`S_FMT`.

## Verdicts

- PASS: P010 and/or QC10C offered and each accepted by `S_FMT`; with
  `--expect-hdr10 yes`, colorspace BT.2020, xfer_func ST 2084, Y'CbCr
  non-constant-luminance; `--expect-quant` matches; no codec-stack fault.
- FAIL: a 10-bit clip offered only 8-bit formats, a format that `S_FMT` does not
  accept, wrong HDR colorimetry, no SOURCE_CHANGE, a kernel fault.
- SKIP: no clip source or 10-bit clip, `python3` missing, no node offering the codec.
  A clip pack that has no 10-bit stream of the codec therefore skips and names it.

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
