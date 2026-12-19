<!-- Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries. -->
<!-- SPDX-License-Identifier: BSD-3-Clause -->

# CheckBusyBoxUtilitiesFunctionality

Checks that selected BusyBox applets are installed as executable symlinks and perform basic operations on the DUT. The runner uses the local filesystem and does not use adb.

## Requirements

- BusyBox applet links for rm, date, uname, ping, and echo must be available in /bin or /usr/bin and point to an executable BusyBox binary.
- The testkit Runner directory, including init_env and shared utilities, must be available.
- The suite directory must be writable for the result file and diagnostics.
- Loopback networking must be available for the ping check.

## Test procedure

The test checks each applet link, then verifies that date returns output, uname -s returns Linux, echo returns the input token, rm removes a test-owned temporary file, and ping receives a loopback response. Ping has a five-second process deadline.

## Outcome

PASS requires all five BusyBox links and their command checks to succeed, including a loopback ping response. FAIL means a required applet is missing, a command fails, or the expected behavior is absent. This runner has no SKIP path.

## Results

The testcase ID is CheckBusyBoxUtilitiesFunctionality. The result is written to CheckBusyBoxUtilitiesFunctionality.res. Unique command logs and kernel diagnostics are retained under results/CheckBusyBoxUtilitiesFunctionality/run-*/.

## Run

From the repository root, change to this suite directory and run:

    cd Runner/suites/System/CheckBusyBoxUtilitiesFunctionality
    ./run.sh
