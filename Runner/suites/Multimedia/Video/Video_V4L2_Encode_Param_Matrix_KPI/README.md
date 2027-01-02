# Video_V4L2_Encode_Param_Matrix_KPI

Measures encode frame rate: one warm-up encode, then `--samples` (default 5) measured encodes of a generated clip. Rate is frames over the wall time of the encode client (`v4l2-ctl`, or `video_enc_probe.py encode` for a requested rate), setup included. A table per sample and median/min/max are printed and written to `results/<suite>/kpi.csv` and `kpi_summary.csv`. A failed or non-conformant sample (frame count, profile, bit depth; the bitrate is printed, its bounds are judged by `Video_V4L2_Encode_Param_Matrix`) is an invalid measurement and FAILs; `--min-fps` is an optional goal on the median.

Base and overlay images. Uses `v4l2-ctl` and `Runner/utils/lib_video_encode.sh`.

## Standalone usage

    ./run.sh --codec h264 --profile high --res 640x480 --rc cbr

| Option | Default | Purpose |
| --- | --- | --- |
| `--codec` | `h264` | h264 or hevc |
| `--profile` | `auto` | baseline, main, high or main10; auto: the first of high, main, baseline the encoder's profile menu offers |
| `--res` | `640x480` | WxH |
| `--rc` | `cbr` | cbr or vbr |
| `--frames` | `60` | clip |
| `--fps` | `auto` | the rate the encoder reports (`VIDIOC_G_PARM`); a rate the encoder offers at `--res` (`VIDIOC_ENUM_FRAMEINTERVALS`) is set on the encode handle by `video_enc_probe.py encode` (`v4l2-ctl` sends single-plane `VIDIOC_S_PARM`, which multiplanar encoders refuse), SKIP outside the offered range |
| `--samples` | `5` | measured encodes |
| `--min-fps` | `0` | optional goal, 0 reports only |

Result: `Video_V4L2_Encode_Param_Matrix_KPI.res`. SKIP when `v4l2-ctl` or `python3` is missing or the first
encode row is not supported by the encoder (no node, size or menu entry).
