# Video_Firmware_Missing_Validation

Verify that the video codec does not decode while its firmware is missing, that
the kernel reports the firmware load failure, and that the codec decodes
bit-identical frames again once the firmware is back.

Yocto uses image-provided tools. Debian, Ubuntu and CentOS may recover missing
mapped commands through the shared package provider, respecting privilege and
image-only/recovery opt-outs. Custom assets still need provisioning.
Logs are retained under `results/Video_Firmware_Missing_Validation/run-*` and
the result is `Video_Firmware_Missing_Validation.res` in the working directory.

Run `./run.sh --exercise 1` as root on an isolated target, with the reference
clips. Run `./run.sh --help` for options.

| Option | Default | Purpose |
| --- | --- | --- |
| `--exercise` | `0` | Explicit opt-in: hides the firmware and rebinds the codec driver |
| `--streams` | `unset` | Reference clip directory or tar archive, such as the published IRIS bundle |
| `--codec` | `h264` | Decode case to run, h264, hevc or vp9 |
| `--app` | installed | `iris_v4l2_test` binary |
| `--app-dir` | `unset` | Directory with a staged `iris_v4l2_test`, used when none is installed |
| `--config` | `base_<codec>Decoder.json` | `iris_v4l2_test` decoder JSON |
| `--firmware` | DT `firmware-name` | Firmware name relative to the firmware root, such as `qcom/vpu/vpu33_p4.mbn` |
| `--timeout` | `60` | Per-operation and readiness deadline in seconds |

The LAVA YAML uses `/home/testkit-media/video_clips_iris.tar.gz` and the staged
`iris_v4l2_test` in `/home/testkit-media/tools/Lava_binaries`, like
Video_Driver_Rebind_Validation. Missing clips or a missing `iris_v4l2_test`
produce SKIP.

Flow:

1. Select the one driver-bound iris, venus or msm_vidc device that owns the
   codec V4L2 nodes, and its firmware: `--firmware`, else the DT
   `firmware-name` of that device (what `iris_load_firmware()` and venus read
   first), else every driver default directory present (`qcom/vpu`,
   `qcom/vpu-*`, `qcom/venus-*`). The firmware file must exist in a search
   root of the kernel firmware loader (custom `firmware_class.path`,
   `updates`, `<release>`, `/lib/firmware`, `/usr/lib/firmware`).
2. Baseline decode, kept for comparison. The codec nodes must have no users.
3. Hide the firmware directory by bind-mounting an empty directory over it in
   every search root. No file is moved, so it works on read-only and OSTree
   roots, and a reboot clears it. The file must no longer be visible.
4. Unbind and bind the driver. A driver that loads firmware at probe (venus)
   must refuse to bind and register no node. A driver that loads it at the
   first open (iris, `iris_core_init()` from `iris_vidc.c`) binds with all its
   nodes and the decode must fail. Either way the kernel must log the firmware
   load failure (`Direct firmware load for <dir>/... failed`, or a firmware
   error of the codec device), so the failure is attributed to the firmware.
   An unbind or bind write that does not finish within `--timeout` fails.
   The console then shows where the write waits (State, wchan, syscall and
   kernel stack), the codec runtime PM state (also logged before the
   unbind), every task in uninterruptible sleep, every task in any state,
   TASK_IDLE included, whose stack is in the driver core, runtime PM, codec
   driver or SCM/PAS paths, any process holding a codec node and the kernel
   log since the write.
5. Unhide the firmware. A probe-time driver is bound again. The node set must
   return and the next decode must pass and equal the baseline frames, with no
   rebind for an open-time driver, so a driver left in an error state fails.

Kernel faults (BUG, WARNING, Oops attributed to the codec or V4L2 stack) in
the baseline or later fail the test. Cleanup unmounts every firmware mask
first, then rebinds the original driver if the test left the device unbound,
on every exit. The exception is a bind or unbind writer that survived KILL:
it still holds the device lock in the kernel, so the rebind is not attempted
and the console says the target needs a reboot to restore the codec. The LAVA definition sets `EXERCISE: "1"`, direct runs need
`--exercise 1` and root.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
