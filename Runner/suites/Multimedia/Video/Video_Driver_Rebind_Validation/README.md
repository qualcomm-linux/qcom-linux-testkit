# Video_Driver_Rebind_Validation

Verify hardware decode correctness after driver unbind and rebind.

Yocto uses image-provided tools. Debian, Ubuntu and CentOS may recover missing
mapped commands through the shared package provider, respecting privilege and
image-only/recovery opt-outs. Custom assets still need provisioning.
Missing optional evidence produces SKIP, an observed
mismatch or malformed evidence produces FAIL. Logs are retained under
`results/Video_Driver_Rebind_Validation/run-*` and the result is `Video_Driver_Rebind_Validation.res` in the working directory.

Run `./run.sh --help` for options.

| Option | Default | Purpose |
| --- | --- | --- |
| `--exercise` | `0` | Explicit rebind opt-in on an isolated target |
| `--streams` | `unset` | Reference clip directory or tar archive, such as the published IRIS bundle |
| `--codec` | `h264` | Decode case to run, h264, hevc or vp9 |
| `--app` | installed | `iris_v4l2_test` binary |
| `--app-dir` | `unset` | Directory with a staged `iris_v4l2_test`, used when none is installed |
| `--config` | `base_<codec>Decoder.json` | `iris_v4l2_test` decoder JSON |
| `--timeout` | `60` | Per-operation and readiness deadline in seconds |

The LAVA YAML uses `/home/testkit-media/video_clips_iris.tar.gz` and the staged
`iris_v4l2_test` in `/home/testkit-media/tools/Lava_binaries`, which the PR
controller injects for Video_V4L2_Runner in the same job. Override `STREAMS`,
`APP` or `APP_FALLBACK_DIR`, or direct-run `--streams`, `--app` or `--app-dir`.
An installed `iris_v4l2_test` takes precedence over the staged copy. The clip
archive is extracted under `results/<suite>/run-*/clips` in the working directory.
Missing clips or a missing `iris_v4l2_test` produce SKIP.

The decode case is the Video_V4L2_Runner `base_<codec>Decoder.json` for
`--codec`, or `--config`. It is run before and after the lifecycle operation
with its output written to the run directory, and both decodes must pass and
produce bit-identical frames. The codec device is the one driver-bound iris or
venus device that owns the registered V4L2 codec nodes, never a camera node.
No driver, firmware or PM policy is selected from a board-name map.
Codec driver faults (BUG, WARNING, Oops attributed to the codec or V4L2 stack)
fail the test, in the baseline window as well as during the unbind, rebind and recovered decode.
The baseline window covers the baseline decode and the 10 s idle period after it. Codec driver error
messages logged there are printed as the driver's baseline, and a codec driver
error message that is absent from the baseline but logged during the unbind, rebind and recovered decode fails the test.

The rebind skips when a process holds a codec node open, found through
`/proc/<pid>/fd`. The unbind must remove the video nodes, the rebind must bind
the original driver and restore the same node count. Cleanup restores only the
original binding and never switches drivers. The LAVA definition sets
`EXERCISE: "1"`, direct runs need `--exercise 1` and root.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
