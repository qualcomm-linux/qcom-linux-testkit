<!-- Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries. -->
<!-- SPDX-License-Identifier: BSD-3-Clause -->

# CheckBusyBoxUtilitiesFunctionality

Checks that selected BusyBox applets are available and perform basic operations on the DUT. An applet may be exposed as an executable symlink or invoked through the BusyBox multi-call binary. The runner uses the local filesystem and does not use adb.

## Requirements

- An executable BusyBox binary must be available in `/bin`, `/usr/bin`, or `PATH`; it may be a standalone file or a symlink.
- Set `REQUIRE_BUSYBOX=true` when BusyBox is required by the selected target; otherwise a missing binary is reported as SKIP.
- BusyBox must include the rm, date, uname, ping, and echo applets. Per-applet symlinks are used when present; otherwise the applets are invoked through the multi-call binary.
- The testkit Runner directory, including init_env and shared utilities, must be available.
- The suite directory must be writable for the result file and diagnostics.
- Loopback networking must be available for the ping check.

## Test procedure

The test uses an applet symlink when available, then invokes the applet through BusyBox's multi-call binary when no link exists. It verifies that date returns output, uname -s returns Linux, echo returns the input token, rm removes a test-owned temporary file, and ping receives a loopback response. Ping has a five-second process deadline.

## Outcome

PASS requires all five BusyBox applets and their command checks to succeed, including a loopback ping response. FAIL means BusyBox was required but missing, an applet is missing, a command fails, or expected behavior is absent. SKIP means BusyBox is optional and absent.

## Results

The testcase ID is CheckBusyBoxUtilitiesFunctionality. The result is written to CheckBusyBoxUtilitiesFunctionality.res. Unique command logs and kernel diagnostics are retained under results/CheckBusyBoxUtilitiesFunctionality/run-*/.

## Run

From the repository root, change to this suite directory and run:

    cd Runner/suites/System/CheckBusyBoxUtilitiesFunctionality
    ./run.sh
