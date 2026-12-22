<!-- Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries. -->
<!-- SPDX-License-Identifier: BSD-3-Clause -->

# CheckWatchdogRunning

Validates watchdog availability through either a root-owned `msm_watchdog` process or a registered Linux watchdog provider with a character device.

## Requirements

- When using the process check, /proc must expose process comm and status entries.
- Alternatively, the target kernel may expose a registered provider in /sys/class/watchdog and its corresponding character device under /dev.
- The testkit Runner directory, including init_env and shared utilities, must be available.
- The suite directory must be writable for the result file and diagnostics.

## Test procedure

The runner first checks numeric /proc entries for an `msm_watchdog` process with effective UID 0. If that process is not available, it checks registered watchdog providers for a readable identity and matching character device. The test does not open or arm the watchdog device. If neither interface is exposed, the test is skipped; a registered but incomplete provider fails.

The test runs locally on the DUT and does not use adb or ps.

## Outcome

PASS requires either a root-owned `msm_watchdog` process or a usable registered watchdog provider. FAIL means an exposed process/provider is malformed or cannot be validated. SKIP means neither watchdog interface is exposed on the DUT.

## Results

The testcase ID is CheckWatchdogRunning. The result is written to CheckWatchdogRunning.res. Kernel diagnostics are retained under results/CheckWatchdogRunning/run-*/kernel/.

## Run

From the repository root, change to this suite directory and run:

    cd Runner/suites/System/CheckWatchdogRunning
    ./run.sh
