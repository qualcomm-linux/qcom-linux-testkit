<!-- Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries. -->
<!-- SPDX-License-Identifier: BSD-3-Clause -->

# CheckDockerCgroupDriver

Checks the cgroup driver reported by the Docker daemon when Docker is part of the target image.

## Requirements

- When Docker is installed, its CLI must be available.
- Set `REQUIRE_DOCKER=true` when the selected target is required to include Docker; otherwise a missing CLI is reported as SKIP.
- The Docker daemon must be running and accessible to the test user.
- Docker must be configured to use the systemd cgroup driver.
- The testkit Runner directory, including init_env and shared utilities, must be available.
- The suite directory must be writable for the result file and diagnostics.

## Test procedure

The runner executes docker info with a 30-second deadline and requires an exact Cgroup Driver: systemd field.

This test validates Docker configuration only. It does not inspect Kubernetes or kubelet configuration despite the K8s suffix in the suite name.

## Outcome

PASS requires docker info to complete and report Cgroup Driver: systemd. FAIL means Docker was required but is missing, or the installed CLI cannot reach the daemon, times out, or reports another cgroup driver. SKIP means Docker is optional and absent.

## Results

The testcase ID is CheckDockerCgroupDriver. The result is written to CheckDockerCgroupDriver.res. Docker output and kernel diagnostics are retained under results/CheckDockerCgroupDriver/run-*/.

## Run

From the repository root, change to this suite directory and run:

    cd Runner/suites/System/CheckDockerCgroupDriver
    ./run.sh
