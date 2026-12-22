<!-- Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries. -->
<!-- SPDX-License-Identifier: BSD-3-Clause -->

# check_busybox_binary

Checks that the DUT exposes an executable BusyBox binary. It accepts a standalone binary or a symlink, in standard locations or on `PATH`, and verifies the binary identifies itself as BusyBox.

## Requirements

- The DUT must provide an executable BusyBox binary in `/bin`, `/usr/bin`, or `PATH`.
- Set `REQUIRE_BUSYBOX=true` when BusyBox is required by the selected target; otherwise a missing binary is reported as SKIP.
- The testkit Runner directory, including init_env and shared utilities, must be available.
- The suite directory must be writable for the result file and diagnostics.

## Test procedure

The runner checks standard BusyBox paths and then `PATH`, requires an executable regular file, and checks its `--help` output for the BusyBox identity. Standalone binaries and symlinked installations are both supported. A missing, non-executable, or non-BusyBox command fails.

The check runs locally on the DUT and does not use adb.

## Outcome

PASS requires an executable BusyBox binary. FAIL means an executable candidate is not BusyBox, or BusyBox was required but missing. SKIP means BusyBox is optional and absent.

## Results

The testcase ID is check_busybox_binary. The result is written to check_busybox_binary.res. Per-run kernel diagnostics are retained under results/check_busybox_binary/run-*/kernel/.

## Run

From the repository root, change to this suite directory and run:

    cd Runner/suites/System/CheckBusyBoxBinary
    ./run.sh
