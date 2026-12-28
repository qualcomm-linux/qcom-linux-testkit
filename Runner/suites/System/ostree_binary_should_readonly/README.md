<!-- Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries. -->
<!-- SPDX-License-Identifier: BSD-3-Clause -->

# ostree_binary_should_readonly

Verify that the executable OSTree binary is stored on a read-only filesystem.

## Checks

- /usr/bin/ostree exists as an executable regular file.
- Use findmnt with a 10-second deadline to identify the containing mount options.
- Require an explicit ro option token; rw or missing mount information fails.

## Requirements and options

- Run on an image that provides /usr/bin/ostree and findmnt.
- The suite directory must be writable for result and timeout diagnostics.

## Run

Run the suite from the repository root with its LAVA definition, or run Runner/suites/System/ostree_binary_should_readonly/run.sh on the DUT after checkout. The test runs locally on the DUT and does not use adb.

## Results and logs

Result: ostree_binary_should_readonly.res. findmnt timeout diagnostics are saved to ostree_binary_should_readonly.timeout.log.

SKIP when `ostree` is absent from PATH, `/ostree` is absent, or `/usr/bin/ostree` is absent, because the target does not provide the OSTree layout or binary this check needs.

PASS when `/usr/bin/ostree` is on a read-only filesystem. FAIL when the OSTree layout is present but `/usr/bin/ostree` is not a regular executable file, `findmnt` or mount information is unavailable or invalid, or the binary is on a writable filesystem.
