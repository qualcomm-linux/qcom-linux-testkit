# Kernel_Build_Validation

Validate that the running kernel and the deployed rootfs come from the same
build. When the kernel supports modules, the rootfs must provide a depmod
indexed module tree (`/lib/modules/<release>` or `/usr/lib/modules/<release>`)
for `uname -r`, and loaded modules without such a tree fail. When
`--expected-release` is supplied, `uname -r` must also equal that value.
Without an expectation and without module evidence the test skips.

The test reads kernel, sysfs and rootfs evidence with image-provided shell
tools only and never installs packages.
Missing optional evidence produces SKIP, an observed
mismatch or malformed evidence produces FAIL. Logs are retained under
`results/Kernel_Build_Validation/run-*` and the result is `Kernel_Build_Validation.res` in the working directory.

Run `./run.sh --help` for options. Supply expected values from the build or job,
never derive them from the running target being checked.

| Option | Default | Purpose |
| --- | --- | --- |
| `--expected-release` | `unset` | Exact expected uname -r value |

Use the complete release, including any source-revision and applied-patch suffix. It does not check the rootfs BUILD_ID or bootloader identity, see Rootfs_Build_Validation and Firmware_Build_Validation.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
