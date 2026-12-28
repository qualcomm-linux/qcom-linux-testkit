<!-- Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries. -->
<!-- SPDX-License-Identifier: BSD-3-Clause -->

# check_ostree_admin_status

Check that the active OSTree deployment reported by ostree admin status exists in the matching deploy directory.

## Checks

- Run ostree admin status with a 15-second deadline.
- Require exactly one active deployment named poky or nodistro with a 64-character hexadecimal checksum and numeric deployment index.
- Check that the exact deployment ID is an entry under /ostree/deploy/<OS>/deploy/.

## Requirements and options

- Run on a deployed OSTree image whose active OS name is poky or nodistro.
- ostree, awk, ls, grep, and cat must be installed; the deployment directory and suite directory must be accessible.

## Run

Run the suite from the repository root with its LAVA definition, or run Runner/suites/System/check_ostree_admin_status/run.sh on the DUT after checkout. The test runs locally on the DUT and does not use adb.

## Results and logs

Result: check_ostree_admin_status.res. Command output is saved to check_ostree_admin_status.status.log; timeout diagnostics go to check_ostree_admin_status.timeout.log.

SKIP when `ostree` is absent from PATH or `/ostree` is absent, because the target does not expose an OSTree deployment layout.

PASS when the status output identifies one supported active deployment and its exact ID exists in the deployment directory. FAIL when the OSTree layout is present but a required command, status field, deployment directory, or matching deployment entry is missing or invalid.
