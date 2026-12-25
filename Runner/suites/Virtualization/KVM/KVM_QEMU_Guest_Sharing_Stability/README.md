# KVM_QEMU_Guest_Sharing_Stability

Repeats the sharing and network validation ITERATIONS times. Every iteration must pass; the first failing iteration is reported with its console tail. After the loop the wrapper checks that no QEMU process, leftover guest work directory or created tap interface leaked. MemAvailable is printed for information only (no ceiling without data).

## Standalone usage

```
./run.sh [--iterations 3] [--transports "9p network"] [--guest-timeout 120] [--tap-if tap0] [--kernel F] [--busybox F] [--mem MiB] [--payload-kb N]
```

Run as root. The YAML params carry the same names and defaults. The wrapper
runs the KVM_QEMU_Guest_Sharing_Network_Validation runner, so the same SKIP
reasons apply (missing qemu, busybox, cpio, virtiofsd, tun, guest kernel
drivers); if every run skips, the result is SKIP with the first reason.
Evidence is kept under `results/KVM_QEMU_Guest_Sharing_Stability`.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
