# PSCI_Domain_Mode_Validation

Validate the PSCI CPU power-domain coordination mode reported by the kernel.

The test reads kernel, sysfs and rootfs evidence with image-provided shell
tools only and never installs packages.
Missing optional evidence produces SKIP, an observed
mismatch or malformed evidence produces FAIL. Logs are retained under
`results/PSCI_Domain_Mode_Validation/run-*` and the result is `PSCI_Domain_Mode_Validation.res` in the working directory.
The matched kernel lines, report count, detected mode and expected mode are
printed to stdout. Matched lines are also saved in `psci-mode-evidence.log`.

Run `./run.sh --help` for options. Supply expected values from the build or job,
never derive them from the running target being checked.

| Option | Default | Purpose |
| --- | --- | --- |
| `--expected-mode` | `unset` | Optional OSI or PC coordination contract |

The boot log is read from `journalctl -k -b`, falling back to `dmesg`. When the runtime DT `psci` node describes CPU power domains the kernel must log exactly one `Initialized CPU PM domain topology` line, otherwise the test fails. A DT without PSCI CPU power domains skips. A cpuidle directory alone does not prove the PSCI coordination mode. This checks domain initialization, while residency and suspend recovery need separate functional tests.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
