<!-- Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries. -->
<!-- SPDX-License-Identifier: BSD-3-Clause -->

# CheckDockerVersion

Checks that the Docker CLI is installed and reports a numeric version.

## Requirements

- The Docker CLI must be installed and runnable by the test user. The daemon is not required for docker --version.
- The testkit Runner directory, including init_env and shared utilities, must be available.
- The suite directory must be writable for the result file and diagnostics.

## Test procedure

The runner executes docker --version with a ten-second deadline. It requires successful exit and a Docker version line containing at least two numeric dot-separated components; package or prerelease suffixes such as +dfsg1 are accepted.

## Outcome

PASS requires docker --version to complete and report a numeric version. FAIL means the CLI is unavailable, times out, exits unsuccessfully, or returns an invalid version line. This runner has no SKIP path.

## Results

The testcase ID is CheckDockerVersion. The result is written to CheckDockerVersion.res. Command output and kernel diagnostics are retained under results/CheckDockerVersion/run-*/.

## Run

From the repository root, change to this suite directory and run:

    cd Runner/suites/System/CheckDockerVersion
    ./run.sh
