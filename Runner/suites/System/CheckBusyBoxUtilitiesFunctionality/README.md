<!-- Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries. -->
<!-- SPDX-License-Identifier: BSD-3-Clause -->

# CheckBusyBoxUtilitiesFunctionality

Checks that selected BusyBox applets are available and perform basic operations on the DUT. An applet may be exposed as an executable symlink or invoked through the BusyBox multi-call binary. The runner uses the local filesystem and does not use adb.

## Requirements

- An executable BusyBox binary must be available in `/bin`, `/usr/bin`, or `PATH`; it may be a standalone file or a symlink.
- Set `REQUIRE_BUSYBOX=true` when BusyBox is required by the selected target; otherwise a missing binary is reported as SKIP.
- BusyBox must include the rm, date, uname, and echo applets. Per-applet symlinks are used when present; otherwise the applets are invoked through the multi-call binary.
- The ping behavior check runs when the BusyBox ping applet is included in the target image. If it is not built into BusyBox, the runner records that subcheck as skipped and still validates the other selected applets.
- Set `REQUIRE_BUSYBOX_PING=true` in plans where the ping applet is a required target capability; a missing ping applet then fails the testcase.
- The testkit Runner directory, including init_env and shared utilities, must be available.
- The suite directory must be writable for the result file and diagnostics.
- Loopback networking must be available when the BusyBox ping applet is present and its check runs.

## Test procedure

The test uses an applet symlink when available, then invokes the applet through BusyBox's multi-call binary when no link exists. It verifies that date returns output, uname -s returns Linux, echo returns the input token, and rm removes a test-owned temporary file. When BusyBox provides ping, it also verifies a loopback response with a five-second process deadline.

## Outcome

PASS requires the rm, date, uname, and echo checks to succeed, plus the ping check when that BusyBox applet is available. The result message states when ping was skipped because the target image does not provide the applet. `REQUIRE_BUSYBOX_PING=true` makes the applet mandatory. FAIL means BusyBox was required but missing, a required applet is missing, a command fails, or expected behavior is absent. SKIP means BusyBox is optional and absent.

## Results

The testcase ID is CheckBusyBoxUtilitiesFunctionality. The result is written to CheckBusyBoxUtilitiesFunctionality.res. Unique command logs and kernel diagnostics are retained under results/CheckBusyBoxUtilitiesFunctionality/run-*/.

## Run

From the repository root, change to this suite directory and run:

    cd Runner/suites/System/CheckBusyBoxUtilitiesFunctionality
    ./run.sh
