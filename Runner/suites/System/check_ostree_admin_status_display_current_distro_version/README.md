<!-- Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries. -->
<!-- SPDX-License-Identifier: BSD-3-Clause -->

# check_ostree_admin_status_display_current_distro_version

Check that ostree admin status reports a non-empty Version for the active supported deployment.

## Checks

- Run ostree admin status with a 15-second deadline.
- Require exactly one active poky or nodistro deployment with a valid 64-character checksum and numeric deployment index.
- Read exactly one non-empty Version field from that active deployment stanza.

## Requirements and options

- Run on a deployed OSTree image with the supported poky or nodistro status format.
- ostree, awk, and cat must be installed; the suite directory must be writable.

## Run

Run the suite from the repository root with its LAVA definition, or run Runner/suites/System/check_ostree_admin_status_display_current_distro_version/run.sh on the DUT after checkout. The test runs locally on the DUT and does not use adb.

## Results and logs

Result: check_ostree_admin_status_display_current_distro_version.res. Status output and timeout diagnostics use .status.log and .timeout.log suffixes.

SKIP when `ostree` is absent from PATH or `/ostree` is absent, because the target does not expose an OSTree deployment layout.

PASS when the active supported deployment has exactly one non-empty Version field. FAIL when the OSTree layout is present but `ostree admin status` fails, a required command is missing, or the active deployment/version output is missing or invalid.
