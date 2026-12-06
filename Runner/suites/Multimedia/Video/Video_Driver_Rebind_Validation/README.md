# Video_Driver_Rebind_Validation

Verify hardware decode correctness after driver unbind and rebind.

Yocto uses image-provided tools. Debian, Ubuntu and CentOS may recover missing
mapped commands through the shared package provider, respecting privilege and
image-only/recovery opt-outs. Custom assets still need provisioning.
Missing optional evidence produces SKIP, an observed
mismatch or malformed evidence produces FAIL. Logs are retained under
`results/Video_Driver_Rebind_Validation/run-*` and the result is `Video_Driver_Rebind_Validation.res` in the working directory.

Run `./run.sh --help` for options. The job supplies the reference clip directory
and codec. Device and driver identity are derived from the actual hardware decode.

| Option | Default | Purpose |
| --- | --- | --- |
| `--exercise` | `0` | Explicit rebind opt-in on an isolated target |
| `--streams` | `unset` | Extracted reference clips, including the published IRIS bundle |
| `--codec` | `h264` | One codec to validate, h264, hevc or vp9 |
| `--ffmpeg` | `ffmpeg` | Installed FFmpeg binary or path |
| `--timeout` | `60` | Per-operation and readiness deadline in seconds |

Requires Video_Codec_Quality from PR #643 and image-provided FFmpeg/v4l2-ctl.
The LAVA YAML uses `/home/testkit-media/video`, provisioned by the job from
`video_clips_iris.tar.gz`. Override `STREAMS` or direct-run `--streams` for another
directory. Existing `codec-*` references take precedence, otherwise `.h264`,
`.264`, `.h265`, `.hevc`, `.vp9` or VP9 `.ivf` clips are selected for the requested codec.
The original files are not renamed, and missing clips still produce SKIP.
The baseline verifier identifies the actual FFmpeg-selected codec device.
The same device must decode correctly after the lifecycle operation.
No driver, firmware or PM policy is selected from a board-name map.
Rebind requires root and fuser. It refuses active clients and restores only its
original driver binding, including on interruption. Do not run beside other video jobs.

On an isolated target, opt in through the CLI:

```sh
./run.sh --exercise 1 --streams /path/to/reference-clips --codec h264
```

The LAVA definition enables rebind with `EXERCISE: "1"` by default. Override it
with `EXERCISE: "0"` to skip, and set `STREAMS` to the provisioned clip directory.
The YAML forwards these to the CLI, no exported environment variable is required.
Direct `run.sh` execution still defaults to `--exercise 0`.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
