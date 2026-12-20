# Firmware_Build_Validation

Validate the firmware-published BIOS version against the deployment contract.

The test reads kernel, sysfs and rootfs evidence with image-provided shell
tools only and never installs packages.
Missing optional evidence produces SKIP, an observed
mismatch or malformed evidence produces FAIL. Logs are retained under
`results/Firmware_Build_Validation/run-*` and the result is `Firmware_Build_Validation.res` in the working directory.

Run `./run.sh --help` for options. Supply expected values from the build or job,
never derive them from the running target being checked.

| Option | Default | Purpose |
| --- | --- | --- |
| `--expected-version` | `unset` | Exact expected SMBIOS BIOS version |

Verdicts:

| Evidence | Result |
| --- | --- |
| No SMBIOS table (`/sys/firmware/dmi/tables/DMI` and `/sys/class/dmi/id` absent) | SKIP, the firmware publishes no BIOS version |
| SMBIOS table present, `bios_version` absent or blank | FAIL, the firmware must fill the SMBIOS Type 0 BIOS Version string |
| `bios_version` present, no `--expected-version` | SKIP, no independent expectation |
| `bios_version` equals `--expected-version` | PASS |
| `bios_version` differs from `--expected-version` | FAIL |

The DMI attributes the kernel exposes are logged as `DMI-ID` evidence.

This checks the SMBIOS BIOS version only. It does not establish the identity of every secure firmware or boot stage. Firmware with console-only identity needs a LAVA boot-console assertion.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
