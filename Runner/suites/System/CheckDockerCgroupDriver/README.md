<!-- Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries. -->
<!-- SPDX-License-Identifier: BSD-3-Clause -->

# CheckDockerCgroupDriver

Checks the cgroup driver reported by the Docker daemon when Docker is part of the target image.

## Requirements

- When Docker is installed, its CLI must be available.
- The runner checks `PATH` and standard install locations. Set `DOCKER_BINARY` to an absolute path when the CLI is installed elsewhere.
- Set `REQUIRE_DOCKER=true` when the selected target is required to include Docker; otherwise a missing CLI is reported as SKIP.
- The Docker daemon must be running and accessible to the test user.
- Docker must report a supported cgroup driver (`systemd` or `cgroupfs`). Set `EXPECTED_CGROUP_DRIVER` to `systemd` or `cgroupfs` when a target plan requires an exact driver; the default `auto` accepts either supported driver.
- The testkit Runner directory, including init_env and shared utilities, must be available.
- The suite directory must be writable for the result file and diagnostics.

## Test procedure

The runner resolves the Docker CLI from `PATH`, standard install locations, or `DOCKER_BINARY`, then executes `docker info` with a 30-second deadline. It verifies that Docker reports either `Cgroup Driver: systemd` or `Cgroup Driver: cgroupfs`. When `EXPECTED_CGROUP_DRIVER` is set to one of those values, the runner also requires an exact match.

This test validates Docker configuration only. It does not inspect Kubernetes or kubelet configuration despite the K8s suffix in the suite name.

## Outcome

PASS requires docker info to complete and report a supported cgroup driver, and to match `EXPECTED_CGROUP_DRIVER` when a specific value is configured. FAIL means Docker was required but its CLI could not be found, the installed CLI cannot reach the daemon, it times out, or it reports an unsupported or unexpected driver. SKIP means Docker is optional and its CLI could not be found in `PATH` or standard locations.

## Results

The testcase ID is CheckDockerCgroupDriver. The result is written to CheckDockerCgroupDriver.res. Docker output and kernel diagnostics are retained under results/CheckDockerCgroupDriver/run-*/.

## Run

From the repository root, change to this suite directory and run:

    cd Runner/suites/System/CheckDockerCgroupDriver
    ./run.sh
