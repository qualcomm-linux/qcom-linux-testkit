<!-- Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries. -->
<!-- SPDX-License-Identifier: BSD-3-Clause -->

# CheckWatchdogRunning

Validates watchdog availability through either a root-owned `msm_watchdog` process or a registered Linux watchdog provider. Registration is confirmed by a matching `/dev` character device or by the kernel's sysfs device number.

## Requirements

- When using the process check, /proc must expose process comm and status entries.
- Alternatively, the target kernel may expose a registered provider in `/sys/class/watchdog` and either a corresponding character device under `/dev` or a valid `dev` major:minor sysfs attribute.
- The testkit Runner directory, including init_env and shared utilities, must be available.
- The suite directory must be writable for the result file and diagnostics.

## Test procedure

The runner first checks numeric `/proc` entries for an `msm_watchdog` process with effective UID 0. If that process is not available, it checks registered watchdog providers and accepts either a matching character device or a valid kernel device number. Provider identity is logged when available but is not required to establish registration. The test does not open or arm the watchdog device. If neither interface is exposed, the test is skipped; a registered provider without usable registration evidence fails.

The test runs locally on the DUT and does not use adb or ps.

## Outcome

PASS requires either a root-owned `msm_watchdog` process or a registered watchdog provider confirmed by `/dev` or sysfs. FAIL means an exposed process/provider cannot be validated. SKIP means neither watchdog interface is exposed on the DUT.

## Results

The testcase ID is CheckWatchdogRunning. The result is written to CheckWatchdogRunning.res. Kernel diagnostics are retained under results/CheckWatchdogRunning/run-*/kernel/.

## Run

From the repository root, change to this suite directory and run:

    cd Runner/suites/System/CheckWatchdogRunning
    ./run.sh
