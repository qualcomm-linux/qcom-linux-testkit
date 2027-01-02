# ARM64_Boot_Mode_Validation

Validate consistent Arm64 CPU entry exception levels.

The test reads kernel, sysfs and rootfs evidence with image-provided shell
tools only and never installs packages.
Missing optional evidence produces SKIP, an observed
mismatch or malformed evidence produces FAIL. Logs are retained under
`results/ARM64_Boot_Mode_Validation/run-*` and the result is `ARM64_Boot_Mode_Validation.res` in the working directory.
The matched kernel lines, report count, detected mode and expected mode are
printed to stdout. Matched lines are also saved in `entry-mode-evidence.log`.

Run `./run.sh --help` for options. Supply expected values from the build or job,
never derive them from the running target being checked.

| Option | Default | Purpose |
| --- | --- | --- |
| `--expected-mode` | `unset` | Optional EL1 or EL2 contract, otherwise require consistent entry |

The boot log is read from `journalctl -k -b`, falling back to `dmesg`, and must contain exactly one `CPU: All CPU(s) started at EL1/EL2` line and no `CPUs started in inconsistent modes` warning. EL1 and EL2 are both valid unless the job supplies a specific expectation. This checks kernel entry mode, not successful KVM guest execution.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
