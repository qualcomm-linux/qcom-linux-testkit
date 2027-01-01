<!-- Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries. -->
<!-- SPDX-License-Identifier: BSD-3-Clause -->

# gdb_stability

Repeat gdb attach, pc read and detach against one test-owned sleep ITERATIONS times; target must keep running every cycle and file descriptors must not grow. Base build (packagegroup-qcom-utilities).

## Image matrix

gdb is installed by `packagegroup-qcom-utilities` (base image and overlay/Config 2). A missing gdb on Yocto is a FAIL by default (`REQUIRE_GDB=true`); `REQUIRE_GDB=false` makes it a SKIP.

On Yocto gdb is image-managed and never installed; The YAML and the runner both default `REQUIRE_GDB=true` (the base image ships gdb). The Debian, Ubuntu and CentOS images do not ship gdb: there the shared package provider installs the `gdb` package, and when that fails the suite SKIPs whatever `REQUIRE_GDB` says.

## Standalone usage

    ./run.sh [--require-gdb true|false] [--timeout SECONDS] [--iterations N]

YAML params `REQUIRE_GDB`, `GDB_TIMEOUT` and `ITERATIONS` (default 10) map to the same options and defaults. All gdb runs are bounded by the timeout.

## Outcome

PASS: the asserted behaviour was observed. FAIL: it was not, or a run timed out. SKIP: gdb absent (REQUIRE_GDB=false), or ptrace denied to a non-root user.

Result file: `gdb_stability.res`; raw gdb output is printed to the console and kept under `results/gdb_stability/`.
