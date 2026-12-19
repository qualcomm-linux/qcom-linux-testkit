<!-- Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries. -->
<!-- SPDX-License-Identifier: BSD-3-Clause -->

# CheckDockerCgroupDriver

Checks the cgroup driver reported by the Docker daemon on the DUT.

## Requirements

- The Docker CLI must be installed.
- The Docker daemon must be running and accessible to the test user.
- Docker must be configured to use the systemd cgroup driver.
- The testkit Runner directory, including init_env and shared utilities, must be available.
- The suite directory must be writable for the result file and diagnostics.

## Test procedure

The runner executes docker info with a 30-second deadline and requires an exact Cgroup Driver: systemd field.

This test validates Docker configuration only. It does not inspect Kubernetes or kubelet configuration despite the K8s suffix in the suite name.

## Outcome

PASS requires docker info to complete and report Cgroup Driver: systemd. FAIL means the Docker CLI or accessible daemon is unavailable, the command times out, or another cgroup driver is reported. This runner has no SKIP path.

## Results

The testcase ID is CheckDockerCgroupDriver. The result is written to CheckDockerCgroupDriver.res. Docker output and kernel diagnostics are retained under results/CheckDockerCgroupDriver/run-*/.

## Run

From the repository root, change to this suite directory and run:

    cd Runner/suites/System/CheckDockerCgroupDriver
    ./run.sh
