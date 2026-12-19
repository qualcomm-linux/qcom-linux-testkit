<!-- Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries. -->
<!-- SPDX-License-Identifier: BSD-3-Clause -->

# CheckWatchdogRunning

Validates that the DUT exposes an msm_watchdog process with effective UID 0 through /proc.

## Requirements

- /proc must be mounted, readable, and expose process comm and status entries.
- The target kernel must provide a process named msm_watchdog.
- The testkit Runner directory, including init_env and shared utilities, must be available.
- The suite directory must be writable for the result file and diagnostics.

## Test procedure

The runner scans numeric /proc entries, matches the process name exactly, and reads the effective UID from the Uid field. It passes only when an instance with effective UID 0 is found. If a matching process is visible but its UID cannot be read, the test fails with an evidence error.

The test runs locally on the DUT and does not use adb or ps.

## Outcome

PASS requires a visible msm_watchdog process whose effective UID is 0. FAIL means /proc is unavailable, the process is absent, or its UID cannot be verified. This runner has no SKIP path.

## Results

The testcase ID is CheckWatchdogRunning. The result is written to CheckWatchdogRunning.res. Kernel diagnostics are retained under results/CheckWatchdogRunning/run-*/kernel/.

## Run

From the repository root, change to this suite directory and run:

    cd Runner/suites/System/CheckWatchdogRunning
    ./run.sh
