# KVM_QEMU_Guest_Sharing_Concurrency

Starts N guests together (bounded by online CPUs), each with its own share directory, token and result file, waits for every runner and requires each to pass with its own sha256 read and write-back verified. Isolation failure (one guest seeing another payload) shows as a checksum or token mismatch.

Image applicability: as in ../KVM_QEMU_Guest_Sharing_Network_Validation/README.md (packaging matrix): Yocto qcom-distro images only; the Debian, Ubuntu and CentOS images ship no QEMU. Without `/dev/kvm` the guests SKIP unless `--allow-tcg` (or `ALLOW_TCG=1`) is given, because a TCG guest is not KVM coverage.

## Standalone usage

```
./run.sh [--guests 2] [--transport 9p|virtiofs] [--guest-timeout 180] [--kernel F] [--busybox F] [--mem MiB] [--payload-kb N]
```

Run as root. The YAML params carry the same names and defaults. The wrapper
runs the KVM_QEMU_Guest_Sharing_Network_Validation runner, so the same SKIP
reasons apply (missing qemu, busybox, virtiofsd, tun, guest kernel
drivers); if every run skips, the result is SKIP with the first reason.
Each guest's output is printed to the console as it runs, every line tagged
`[guestN]`, and kept under `results/KVM_QEMU_Guest_Sharing_Concurrency`. A FAIL
found by the wrapper itself also prints the host kernel log since the start.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
