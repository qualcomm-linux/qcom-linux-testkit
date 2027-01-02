# Video_V4L2_Encode_Param_Matrix_Stability

Repeats one conformant encode (default h264, the first offered of high, main and baseline, 640x480 CBR) `--iterations` times (default 10). Every iteration must pass the frame count, profile and bit depth checks of the matrix suite (the bitrate is printed, its bounds are judged by `Video_V4L2_Encode_Param_Matrix`); the harness shell fd count must not grow, no encode process of this test (`v4l2-ctl`, or `video_enc_probe.py` for a requested rate) may still hold the encoder node open after an encode returns (encode clients that predate the test and other clients of the node, such as media services, are ignored), kmemleak (debug build only) must report no new iris/venus objects, `MemAvailable` change is printed per iteration (FAIL only when `--mem-drop-kb` > 0 is supplied, no ceiling is invented), and new iris/venus/vpu kernel errors FAIL.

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
| `--iterations` | `10` | encodes |
| `--mem-drop-kb` | `0` | optional MemAvailable drop goal, 0 reports only |

Result: `Video_V4L2_Encode_Param_Matrix_Stability.res`. SKIP when `v4l2-ctl` or `python3` is missing or the first
encode row is not supported by the encoder (no node, size or menu entry).
