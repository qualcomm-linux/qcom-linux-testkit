# Video_V4L2_Encode_Param_Matrix

Encoder parameter conformance on the V4L2 m2m encoder (iris or venus) through
`v4l2-ctl`, with generated input (moving gradient, NV12 or P010, no
proprietary YUV). Base and overlay images.

Each matrix row (codec, profile, resolution, rate control) is encoded and
checked for: frame count, SPS `profile_idc` and bit depth (parsed by the
bundled `Runner/utils/video_enc_probe.py`), CAVLC in every PPS of an AVC
Baseline stream (H.264 A.2.1; the PPS entropy mode is printed), average bitrate (CBR within `--cbr-tol` percent, VBR at
most `--vbr-over` percent over target) and, with `ffmpeg` and NV12 input,
decode-back PSNR >= `--min-psnr`. A new kernel error from iris, venus or vpu
during the run FAILs.

## Standalone usage

    ./run.sh --codecs "h264 hevc" --resolutions "640x480 1920x1080" --rc cbr

| Option | Default | Purpose |
| --- | --- | --- |
| `--codecs` | `auto` | codecs; auto: those an encoder node lists on capture with NV12 output |
| `--h264-profiles` | `auto` | AVC profiles; auto: the `h264_profile` menu entries among baseline, main, high |
| `--hevc-profiles` | `auto` | HEVC profiles; auto: the `hevc_profile` menu entries among main and main10 (main10 only with P010 input), main with the driver default when the menu is absent |
| `--resolutions` | `auto` | WxH rows; auto: 320x240, 640x480, 1280x720 and 1920x1080, each kept only when `ENUM_FRAMESIZES` of the encoder offers it (the console says which are left out) |
| `--rc` | `cbr vbr` | rate control |
| `--frames` | `60` | clip length |
| `--fps` | `auto` | the rate the encoder reports (`VIDIOC_G_PARM`), used in the bitrate maths; a list of rates adds a row per rate, see below |
| `--bpp-milli` | `100` | target bitrate = W*H*fps*bpp/1000, at least 1 |
| `--cbr-tol`, `--vbr-over` | `10`, `20` | bitrate gates in percent |
| `--min-psnr` | `25` | PSNR floor in dB |
| `--device` | auto | encoder node |
| `--timeout` | `120` | per-encode seconds |

Result: `Video_V4L2_Encode_Param_Matrix.res`; logs under `results/Video_V4L2_Encode_Param_Matrix`.

## SKIP reasons

The suite SKIPs when `v4l2-ctl` or `python3` is missing, and per row when no node
lists the codec/raw format pair, the size is outside ENUM_FRAMESIZES, or the
profile or bitrate-mode control or menu entry is not enumerated (QUERYCTRL/QUERYMENU; the SKIP reason says which and the console lists the profile and level controls).

With `--fps auto` each row runs at the rate the encoder reports through `VIDIOC_G_PARM`
(30 fps assumed and logged as assumed when it reports none). A requested rate outside
the rates the encoder offers at the row size (`VIDIOC_ENUM_FRAMEINTERVALS`) SKIPs the
row with the offered range. A rate it offers but does not run at cannot be set with
`v4l2-ctl`: it sends `VIDIOC_S_PARM` with the single-plane buffer types
(`utils/v4l2-ctl/v4l2-ctl-misc.cpp` in v4l-utils), which a multiplanar driver such as
iris refuses, and the rate belongs to the open file. Such a row is encoded by
`video_enc_probe.py encode`, which sets the same formats, crop and controls, sets the
rate with `VIDIOC_S_PARM` on the CAPTURE and OUTPUT multiplanar queues of its own
handle and prints both rates read back. An offered rate the encoder refuses or does
not keep is a FAIL; on a node that enumerates no frame intervals the refusal SKIPs the
row. The `[ROW]` line names the client.
The crop rectangle is set to the requested size so `v4l2-ctl` reads unpadded frames
(the driver pads the format to 128x32).

## Rate-control evidence

Every encode prints the controls it sets (`[SET]`, `VIDIOC_S_EXT_CTRLS` through
`v4l2-ctl --set-ctrl`), the rate-control controls the node registers read back
from the same file handle (`[READBACK]`: bitrate, bitrate mode, frame-level RC,
minimum and maximum QP, entropy mode, GOP size, B-frames, profile and level;
`v4l2-ctl` reads them after `S_FMT` and the control writes, before it starts
streaming, and the driver applies them to the firmware at `STREAMON`), and the
QP of every H.264 and HEVC slice parsed from the slice headers (`[PROBE]`,
`qp_inter_avg`, `qp_inter_max` and `qp_inter_at_max=<n>/<m>` over the P and B
slices). The target is not reachable on this content when a row overshoots
while most P/B slices sit at the maximum QP read back, or undershoots while
the P/B slice QP average is within 1 of the minimum (0 and 51 when no QP
control is registered). An overshoot with QP headroom is encoded once more
with frame-level rate control off and the I and P frame QP at the maximum
(`[FLOOR]`, the fewest bits this encoder spends on the clip); a floor above
the bound, with every P/B slice at that QP, also makes the target
unreachable. Such a row is encoded again at a reachable target (`[CALIBRATE]`:
twice the floor when it was measured, else the bitrate measured at the QP
limit), which must then meet the same bound. Any other miss is a
rate-control FAIL and says why (QP headroom, floor within reach, floor not
applied); a miss with no parsed slice QP says that no QP evidence exists.
A VBR row whose stream is identical to the CBR stream of the same row before
it FAILs with `[EVIDENCE] ... CBR and VBR streams are identical: the
rate-control mode was not applied`.

## Not covered yet

RC_OFF slice-QP, B-frame and CABAC/CAVLC variants, level_idc/tier checks, 4K and
8K rows through the iris_v4l2_test path, QC08C/QC10C compressed input and the two-encoder
concurrency level are open gaps for follow-up suites. Stability and KPI are in
`Video_V4L2_Encode_Param_Matrix_Stability` and `_KPI`.

## Notes

- Bitrate bounds (CBR +/-10 %, VBR +20 %) and the 25 dB PSNR floor are provisional defaults from the encode-matrix specification, not measured multi-board data; the bitrate is averaged over the whole short clip including the first IDR. Tune with `--cbr-tol`, `--vbr-over`, `--min-psnr`, or `--frames` for a longer clip.
- PSNR needs `ffmpeg` and NV12 input. Without ffmpeg (or for P010/main10) the row message reads `psnr=not-evaluated`; structural checks still apply: frame count, SPS profile and bit depth, a bitrate upper bound and a floor of 16 bytes per frame (`MIN_FRAME_BYTES`) against near-empty slices.
- Each row generates its raw input under `results/`; a 1080p NV12 row of 60 frames is about 190 MB, so use `--frames` to shrink it on small targets. Files are removed at exit.
- Open gaps: concurrent encoders (two 1080p sessions), level/tier selection, B-frames and 4K+ rows are not covered by this series.
