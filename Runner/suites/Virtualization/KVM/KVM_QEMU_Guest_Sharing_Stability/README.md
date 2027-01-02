# KVM_QEMU_Guest_Sharing_Stability

Repeats the sharing and network validation ITERATIONS times. Every iteration must pass and the loop stops at the first failing one. Each iteration's output is printed to the console as it runs, every line tagged `[iterN]`; a FAIL found by the wrapper also prints the host kernel log since the start. After the loop the wrapper checks that no QEMU process, leftover guest work directory or created tap interface leaked. MemAvailable is printed for information only (no ceiling without data).

Image applicability: as in ../KVM_QEMU_Guest_Sharing_Network_Validation/README.md (packaging matrix): Yocto qcom-distro images only; the Debian, Ubuntu and CentOS images ship no QEMU. Without `/dev/kvm` the guests SKIP unless `--allow-tcg` (or `ALLOW_TCG=1`) is given, because a TCG guest is not KVM coverage.

## Standalone usage

```
./run.sh [--iterations 3] [--transports "9p network"] [--guest-timeout 120] [--tap-if tap0] [--kernel F] [--busybox F] [--mem MiB] [--payload-kb N]
```

Run as root. The YAML params carry the same names and defaults. The wrapper
runs the KVM_QEMU_Guest_Sharing_Network_Validation runner, so the same SKIP
reasons apply (missing qemu, busybox, virtiofsd, tun, guest kernel
drivers); if every run skips, the result is SKIP with the first reason.
Evidence is kept under `results/KVM_QEMU_Guest_Sharing_Stability`.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
