<!-- Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries. -->
<!-- SPDX-License-Identifier: BSD-3-Clause -->

# CheckDockerVersion

Checks that the Docker CLI reports a numeric version when Docker is part of the target image.

## Requirements

- When Docker is installed, its CLI must be executable by the test user. The daemon is not required for `docker --version`.
- The runner checks `PATH` and standard install locations. Set `DOCKER_BINARY` to an absolute path when the CLI is installed elsewhere.
- Set `REQUIRE_DOCKER=true` when the selected target is required to include Docker; otherwise a missing CLI is reported as SKIP.
- The testkit Runner directory, including init_env and shared utilities, must be available.
- The suite directory must be writable for the result file and diagnostics.

## Test procedure

The runner resolves the Docker CLI from `PATH`, standard install locations, or `DOCKER_BINARY`, then executes `docker --version` with a ten-second deadline. It requires successful exit and a Docker version line containing at least two numeric dot-separated components; package or prerelease suffixes such as +dfsg1 are accepted.

## Outcome

PASS requires docker --version to complete and report a numeric version. FAIL means Docker was required but its CLI could not be found, or an installed CLI times out, exits unsuccessfully, or returns an invalid version line. SKIP means Docker is optional and its CLI could not be found in `PATH` or standard locations.

## Results

The testcase ID is CheckDockerVersion. The result is written to CheckDockerVersion.res. Command output and kernel diagnostics are retained under results/CheckDockerVersion/run-*/.

## Run

From the repository root, change to this suite directory and run:

    cd Runner/suites/System/CheckDockerVersion
    ./run.sh
