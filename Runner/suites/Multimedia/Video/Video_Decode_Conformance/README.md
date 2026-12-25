# Video_Decode_Conformance

Hardware V4L2 decode conformance: every frame the hardware decoder produces
from a reference clip must equal a software decode of the same clip, frame
count included, and the result must repeat identically across `--rounds`.

Uses runtime discovery and image-provided tools on Yocto, Debian, Ubuntu and
CentOS. No packages are installed and no driver or firmware is changed.

| Option | Default |
|---|---|
| `--timeout` | `60` |
| `--backend` | `auto` |
| `--ffmpeg` | `ffmpeg` |
| `--streams` | `.` |
| `--codecs` | `h264,hevc,vp9` |
| `--rounds` | `2` |

Run from this suite directory:

```sh
./run.sh --streams /home/testkit-media/video_clips_iris.tar.gz
./run.sh --streams ./clips --codecs h264,hevc --rounds 3
./run.sh --backend gstreamer --streams ./clips
```

`--streams` is a clip directory or a tar archive, for example the
job-injected `video_clips_iris.tar.gz` that the other video suites use. An
archive is extracted under the run directory. The first clip per codec is
taken by name: `<codec>-*`, or `.h264`/`.264` for H.264, `.h265`/`.hevc`/`.265`
for HEVC and `.ivf`/`.webm` for VP9. A codec without a clip, or one that no
runtime V4L2 memory-to-memory node advertises as compressed input (`H264`,
`HEVC`, `VP90`), is a SKIP for that codec.

`--backend auto` selects FFmpeg only when it has a `*_v4l2m2m` decoder for one
of `--codecs`. An FFmpeg without them (common on desktop distributions) falls
back to GStreamer instead of skipping every codec. The Yocto base image ships
GStreamer and no FFmpeg.

- FFmpeg: the clip is decoded by the FFmpeg software decoder and by
  `<codec>_v4l2m2m` into NV12 `framemd5` hashes, which must be complete and
  identical. FFmpeg verbose output must name a runtime codec node.
- GStreamer: needs `gst-launch-1.0`, `gst-inspect-1.0`, a `timeout` with `-s`
  and `-k`, `python3`, `parsebin`, `videoconvert` and the `v4l2h264dec`,
  `v4l2h265dec` or `v4l2vp9dec` element registered for a runtime codec node
  (the default of its `device` property). The reference is a software decoder
  (`avdec_*`, `openh264dec`, `libde265dec`, `vp9dec`) when installed. Without
  one, round 1 of the hardware decode is the reference and later rounds must
  equal it. That is a repeatability check only: it records PASS per round and
  a SKIP saying conformance was not judged for that codec. The suite verdict
  is PASS only when another selected codec was checked against a software
  reference; when no selected codec has one, the verdict is SKIP. The bundled `Runner/utils/yuv_frame_compare.py` compares tightly packed I420
  frames, so clips need a width that is a multiple of 8.

A kernel log mark is taken before the first decode. Faults attributed to the
video stack (`iris`, `venus`, `vidc`, `v4l2`, `videobuf`, `vb2`) after the
mark FAIL, and so do the qcom-iris and qcom-venus firmware error lines (sys
error, watchdog interrupt, cpu watchdog error, SFR message, session error,
video_kernel_error_regex), even when the driver recovers and every frame
matches. Faults of other drivers in the same window are logged as a warning
and not attributed to this suite. SMMU "Unhandled context fault" lines are
printed against the SMMU device, so they are logged as a warning with the
artifact, not attributed.

PASS requires executed functional evidence. Missing optional utilities,
hardware or clips produce an actionable SKIP. Malformed options, failed
decodes, missing hardware evidence or mismatched frames produce FAIL. Logs are
under `./results/Video_Decode_Conformance/run-*`, each invocation starts
fresh. The result file is `./Video_Decode_Conformance.res`.

Yocto parameters:

| Parameter | Default | CLI option |
| --- | --- | --- |
| `TIMEOUT` | `60` | `--timeout` |
| `CODECS` | `h264,hevc,vp9` | `--codecs` |
| `ROUNDS` | `2` | `--rounds` |
| `STREAMS` | `/home/testkit-media/video_clips_iris.tar.gz` | `--streams` |
| `BACKEND` | `null` (`auto`) | `--backend` |
| `FFMPEG` | `null` | `--ffmpeg` |

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
