# KVM_QEMU_Guest_Preempt_Model_Stability

Runs `KVM_QEMU_Guest_Preempt_Model_Validation` `ITERATIONS` times (default 3,
at least 2) with the same guest kernel. Each launch is streamed to the console
tagged `[iterN]`.

PASS: every launch passes and prints the same
`GUEST_IDENTITY release=.. model=.. version=..` line.

FAIL:
- a launch fails or publishes no result;
- the guest build or preemption model changes between launches;
- a launch SKIPs after an earlier one ran.

SKIP: the first launch SKIPs (no QEMU, busybox, guest kernel or `/dev/kvm`);
its reason is repeated.

On a guest build that is not real-time, each launch records its RT identity
case as SKIP and the suite still requires the launches to pass. The image
applicability is the Validation README's.

```
./run.sh [--iterations N] [--guest-kernel FILE] [--vcpus N|max] [--mem MiB]
         [--busybox FILE] [--guest-timeout S] [--allow-tcg]
```

LAVA parameters: `ITERATIONS` (3), `GUEST_KERNEL`, `VCPUS` (2), `GUEST_TIMEOUT` (120).

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
