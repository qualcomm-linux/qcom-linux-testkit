<!-- Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries. -->
<!-- SPDX-License-Identifier: BSD-3-Clause -->

# check_efivars_runtime_variables

Verify that EFI runtime variables are exposed through efivarfs.

## Checks

- /sys/firmware/efi/efivars exists and is readable.
- Each configured required variable has a filename with the expected name and a GUID suffix.
- Optional variables are reported when present and do not fail the test when absent. By default, BootCurrent is required while OsIndications and CapsuleMax are optional.

## Requirements and options

- Run on a DUT booted in EFI mode with efivarfs mounted and readable.
- The DUT must provide ls and tr; the suite directory must be writable.
- LAVA parameters REQUIRED_VARIABLES and OPTIONAL_VARIABLES accept whitespace-separated names from BootCurrent, OsIndications, and CapsuleMax.

## Run

Run the suite from the repository root with its LAVA definition, or run Runner/suites/System/check_efivars_runtime_variables/run.sh on the DUT after checkout. The test runs locally on the DUT and does not use adb.

## Results and logs

Result: check_efivars_runtime_variables.res. LAVA params default to REQUIRED_VARIABLES="BootCurrent" and OPTIONAL_VARIABLES="OsIndications CapsuleMax".

SKIP when `$EFIVARS_DIR` (`/sys/firmware/efi/efivars`) is absent, because the target is not exposing EFI runtime variables.

PASS when the directory is readable and all configured required variables have valid GUID suffixes. FAIL when efivarfs is present but unreadable, a required command or configured required variable is missing, or a parameter is invalid.
