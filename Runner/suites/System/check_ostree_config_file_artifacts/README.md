<!-- Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries. -->
<!-- SPDX-License-Identifier: BSD-3-Clause -->

# check_ostree_config_file_artifacts

Validate an OSTree loader entry and the boot artifacts it references.

## Checks

- Read regular files matching /boot/loader/entries/ostree-1*.conf.
- Require an ostree= deployment path for poky or nodistro with a 64-character checksum and numeric index.
- Accept an EFI image under /boot/ostree or /boot/EFI when an efi directive is used; otherwise require linux and initrd directives whose referenced files are readable under /boot/ostree.
- Reject artifact paths outside /ostree or containing a parent-directory component.

## Requirements and options

- Run on an OSTree system using loader entries under /boot/loader/entries.
- awk, cat, and grep must be installed; referenced files and suite directory must be readable/writable.

## Run

Run the suite from the repository root with its LAVA definition, or run Runner/suites/System/check_ostree_config_file_artifacts/run.sh on the DUT after checkout. The test runs locally on the DUT and does not use adb.

## Results and logs

Result: check_ostree_config_file_artifacts.res. Captured entry contents are saved to check_ostree_config_file_artifacts.log.

SKIP when `ostree` is absent from PATH, `/ostree` is absent, or no `/boot/loader/entries/ostree-1*` entries exist, because the target does not expose the expected OSTree systemd-boot layout.

PASS when at least one matching entry has a valid deployment path and readable referenced boot artifacts. FAIL when a matching OSTree entry exists but its contents, required commands, or referenced artifacts are invalid or unreadable.
