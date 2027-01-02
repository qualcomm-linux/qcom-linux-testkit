# KVM_Display_Bringup_Validation

Functional suite, base image (Yocto base and overlay ship KVM and the DRM/MSM display stack).
Needs a connected display (HDMI/DP/LVDS) on the board.

Checks: the DRM connector is `connected`, `enabled` and in a mode (debugfs
state, sysfs `modes` fallback); then, while the bundled AArch64 KVM guest
(`Runner/utils/kvm_vcpu_exit.py`) runs in a loop on the host, the connector
stays connected, enabled in the same mode and display interrupts
(dpu/mdss lines of /proc/interrupts) keep advancing. Display kernel errors in
the window FAIL.

Result: SKIP with no connected connector, no /dev/kvm or non-Arm64 host.
FAIL when the display is not up, drops, changes mode, stops presenting
(no display interrupt for `--stall-seconds`, judged only when the baseline
window without a guest showed interrupts) or the guest fails.
An idle display raises no display interrupts, so the suite starts a frame
source first (`kvm_display_frame_source_start` in lib_kvm.sh): weston-simple-shm
when a compositor runs, else `modetest -M msm -s <conn>:<mode> -v` page
flipping in the connector's current mode. No interrupt movement although a
frame source ran is FAIL. SKIP only when no frame source can be started
(no modetest, no compositor client); the SKIP names the reason.

## Standalone usage

    ./run.sh [--guest-seconds 20] [--base-seconds 4] [--sample-seconds 2] \
             [--stall-seconds 10] [--connector card0-HDMI-A-1]

YAML params map one to one to these options. Results: `KVM_Display_Bringup_Validation.res`,
evidence under `results/KVM_Display_Bringup_Validation/`.

Open gaps (not in this series): modetest mode listing/set, multiple connectors,
guest create/destroy churn during a modeset, concurrency of several guests.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
