# ARM64_Boot_CPU_Validation

Validate that firmware entered the Arm64 kernel on the expected physical boot
CPU: the MPIDR in `Booting Linux on physical CPU` must equal
`--expected-mpidr`. Without an expectation the observed MPIDR is logged and
the test skips; Multi_Core_Boot_Validation already checks the boot CPU against
its DT cpu node.

The test reads kernel, sysfs and rootfs evidence with image-provided shell
tools only and never installs packages.
Missing optional evidence produces SKIP, an observed
mismatch or malformed evidence produces FAIL. Logs are retained under
`results/ARM64_Boot_CPU_Validation/run-*` and the result is `ARM64_Boot_CPU_Validation.res` in the working directory.

Run `./run.sh --help` for options. Supply expected values from the build or job,
never derive them from the running target being checked.

| Option | Default | Purpose |
| --- | --- | --- |
| `--expected-mpidr` | `unset` | Expected physical boot CPU MPIDR in hexadecimal |

Run early enough to retain the boot log. The expected MPIDR comes from the firmware/job contract, not a board-name lookup or the current CPU list.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
