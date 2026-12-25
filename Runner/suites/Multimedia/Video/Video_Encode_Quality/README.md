# Video_Encode_Quality

Hardware V4L2 H.264 and HEVC encode quality: a generated moving pattern is
encoded in hardware, and the stream must decode to every source frame at an
average luma PSNR of at least `--min-psnr`, across `--rounds`.

Uses runtime discovery and image-provided tools on Yocto, Debian, Ubuntu and
CentOS. No packages are installed and no driver or firmware is changed. No
clip is needed.

| Option | Default |
|---|---|
| `--timeout` | `60` |
| `--backend` | `auto` |
| `--ffmpeg` | `ffmpeg` |
| `--codecs` | `h264,hevc` |
| `--rounds` | `2` |
| `--size` | `320x240` |
| `--frames` | `60` |
| `--min-psnr` | `30` |

Run from this suite directory:

```sh
./run.sh
./run.sh --codecs h264 --size 640x480 --frames 120 --min-psnr 32
./run.sh --backend gstreamer --rounds 3
```

A codec is tested only when a runtime V4L2 memory-to-memory node advertises it
as compressed output (`H264`, `HEVC`). `--backend auto` selects FFmpeg only
when it has a `*_v4l2m2m` encoder for one of `--codecs` and the `psnr` and
`testsrc2` filters, otherwise GStreamer.

- FFmpeg: `testsrc2` is encoded by `<codec>_v4l2m2m`. FFmpeg verbose output
  must name a runtime codec node, the software decode must have `--frames`
  frames, and the luma (`y:`) PSNR of the FFmpeg `psnr` filter against the
  same `testsrc2` source must reach `--min-psnr`, the same luma measure as the
  GStreamer path.
- GStreamer: needs `gst-launch-1.0`, `gst-inspect-1.0`, a `timeout` with `-s`
  and `-k`, `python3`, `videotestsrc`, `tee`, `queue`, `videoconvert`,
  `filesrc`/`filesink`, the parser (`h264parse`, `h265parse`) and the
  `v4l2h264enc` or `v4l2h265enc` element registered for a runtime codec node.
  One moving `videotestsrc` SMPTE pattern feeds the encoder and, through a
  `tee`, a raw I420 reference, so source and output are frame aligned. The
  stream is decoded by a software decoder (`avdec_h264`/`openh264dec`,
  `avdec_h265`/`libde265dec`) when installed and by the hardware decoder. The
  first decode must have `--frames` frames at the PSNR floor (the worst frame
  is reported), and the hardware decode must equal the software decode frame
  for frame. Without a software decoder, the PSNR covers the hardware encode
  and decode round trip. `--size` needs a width that is a multiple of 8.

A kernel log mark is taken before the first encode. Faults attributed to the
video stack (`iris`, `venus`, `vidc`, `v4l2`, `videobuf`, `vb2`) after the
mark FAIL, and so do the qcom-iris and qcom-venus firmware error lines (sys
error, watchdog interrupt, cpu watchdog error, SFR message, session error,
video_kernel_error_regex), even when the driver recovers and every frame
matches. Faults of other drivers in the same window are logged as a warning
and not attributed to this suite. SMMU "Unhandled context fault" lines are
printed against the SMMU device, so they are logged as a warning with the
artifact, not attributed.

PASS requires executed functional evidence. Missing optional utilities or
hardware produce an actionable SKIP. Malformed options, failed encodes or
decodes, missing hardware evidence, lost frames or PSNR below the floor
produce FAIL. Logs are under `./results/Video_Encode_Quality/run-*`, each
invocation starts fresh. The result file is `./Video_Encode_Quality.res`.

Yocto parameters:

| Parameter | Default | CLI option |
| --- | --- | --- |
| `TIMEOUT` | `60` | `--timeout` |
| `CODECS` | `h264,hevc` | `--codecs` |
| `ROUNDS` | `2` | `--rounds` |
| `SIZE` | `320x240` | `--size` |
| `FRAMES` | `60` | `--frames` |
| `MIN_PSNR` | `30` | `--min-psnr` |
| `BACKEND` | `null` (`auto`) | `--backend` |
| `FFMPEG` | `null` | `--ffmpeg` |

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
