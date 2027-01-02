<!-- Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries. -->
<!-- SPDX-License-Identifier: BSD-3-Clause -->

# check_efi_partition_is_auto_mounted_on_boot

Verify that the boot filesystem is mounted at /boot and has expected EFI and OSTree boot entries.

## Checks

- /boot appears as a mount point in /proc/mounts.
- /boot/EFI, /boot/loader, /boot/ostree, and /boot/loader/entries are directories; /boot/EFI contains a readable .efi executable.
- At least one readable regular file matches ostree-1*.conf in /boot/loader/entries.

## Requirements and options

- Run on a fully booted EFI/OSTree DUT.
- The DUT must provide find, ls, and awk; /proc/mounts and the suite directory must be readable/writable.

## Run

Run the suite from the repository root with its LAVA definition, or run Runner/suites/System/check_efi_partition_is_auto_mounted_on_boot/run.sh on the DUT after checkout. The test runs locally on the DUT and does not use adb.

## Results and logs

Result: check_efi_partition_is_auto_mounted_on_boot.res. The runner prints command diagnostics to the LAVA log.

SKIP when /boot is not a separate mount in /proc/mounts, since this image does not expose the EFI partition mount layout.

PASS when /boot is separately mounted and all expected EFI/OSTree directories, image, and entry are valid. FAIL when the mounted layout is present but a required command or expected directory, image, or entry is missing, unreadable, or invalid.
