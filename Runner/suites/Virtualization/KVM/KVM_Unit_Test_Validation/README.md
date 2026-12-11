# KVM_Unit_Test_Validation

Validate image-provided KVM unit tests with hardware acceleration.

Yocto uses image-provided tools. Debian, Ubuntu and CentOS may recover missing
mapped commands through the shared package provider, respecting privilege and
image-only/recovery opt-outs. Custom assets still need provisioning.
Missing optional evidence produces SKIP, an observed
mismatch or malformed evidence produces FAIL. Logs are retained under
`results/KVM_Unit_Test_Validation/run-*` and the result is `KVM_Unit_Test_Validation.res` in the working directory.

Run `./run.sh --help` for options. Supply expected values from the build or job,
never derive them from the running target being checked.

| Option | Default | Purpose |
| --- | --- | --- |
| `--test-dir` | `unset` | Installed kvm-unit-tests directory, otherwise standard image paths |
| `--tests` | `unset` | Optional space-separated names from the installed test inventory |
| `--timeout` | `900` | Overall execution deadline in seconds |

Provide a trusted, configured and compiled `kvm-unit-tests` bundle, its
configured QEMU or kvmtool runtime, and readable/writable `/dev/kvm`. The suite
does not download or compile test binaries. A minimal ramdisk without these
components skips.

Host availability is checked before bundle discovery or tool recovery.
A disabled KVM build, an explicit kernel KVM opt-out, or unavailable EL2
(including a Gunyah boot without KVM) skips with the detected reason.
Gunyah support alone does not exclude a usable KVM host. Initialization faults
and an unusable `/dev/kvm` fail. Load any required KVM modules before execution
and provide readable kernel logs for pre/post host-health checks.

Use bundle and working-directory paths without whitespace. The upstream runner
does not quote its log-rotation paths, so unsupported paths skip before execution.

Default execution retains upstream manual-only and errata exclusions. It does
not enable `--all`. QEMU-only tests remain skipped in a kvmtool bundle. To cover
them, run this suite separately with `--test-dir` pointing to a QEMU-configured
bundle. Every invocation forces `ACCEL=kvm` and retains its own logs.


Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
