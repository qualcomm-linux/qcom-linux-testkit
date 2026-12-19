<!-- Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries. -->
<!-- SPDX-License-Identifier: BSD-3-Clause -->

# check_busybox_binary

Checks that the DUT exposes an executable BusyBox symlink named /bin/busybox or /usr/bin/busybox pointing to a file named busybox.nosuid.

## Requirements

- The DUT must provide the BusyBox binary at one of the checked paths.
- The testkit Runner directory, including init_env and shared utilities, must be available.
- The suite directory must be writable for the result file and diagnostics.

## Test procedure

The runner checks that the candidate is a symbolic link, that its target basename is busybox.nosuid, and that the resolved target is a regular executable file. A dangling symlink, a non-executable target, or a differently named target fails.

The check runs locally on the DUT and does not use adb.

## Outcome

PASS requires an executable BusyBox symlink to busybox.nosuid at /bin/busybox or /usr/bin/busybox. FAIL means no qualifying link exists or its target cannot be verified. This runner has no SKIP path.

## Results

The testcase ID is check_busybox_binary. The result is written to check_busybox_binary.res. Per-run kernel diagnostics are retained under results/check_busybox_binary/run-*/kernel/.

## Run

From the repository root, change to this suite directory and run:

    cd Runner/suites/System/CheckBusyBoxBinary
    ./run.sh
