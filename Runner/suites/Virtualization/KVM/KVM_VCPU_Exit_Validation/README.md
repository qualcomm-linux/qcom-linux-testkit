# KVM_VCPU_Exit_Validation

Run a tiny AArch64 guest on one KVM vCPU through the `/dev/kvm` ioctl
interface and verify each exit it causes. No VMM, guest kernel or guest image
is needed: the bundled `Runner/utils/kvm_vcpu_exit.py` client places eleven
instructions in one guest RAM slot and drives `KVM_RUN` with Python `ctypes`.

The guest must, in order:

1. write `0x5a5ac0de` to an unmapped MMIO address, `KVM_EXIT_MMIO` write;
2. read the next word, `KVM_EXIT_MMIO` read, and the client returns a cookie;
3. write that cookie back, which proves KVM loaded the read data into `w3`;
4. call PSCI `SYSTEM_OFF` with `hvc #0`, `KVM_EXIT_SYSTEM_EVENT` of type
   `SHUTDOWN`.

Every exit must have the expected reason, address, length, direction and
data. Afterwards the vCPU PC must be the instruction after the HVC and `x4`,
where the guest copied `w3` before the call, must hold the cookie. `x0`-`x3`
are not checked, KVM writes the SMCCC return values there. The kernel log
written during the run must have no KVM errors or KVM-attributed oops/WARN
blocks.

Host availability is checked first with the shared KVM readiness helper. A
kernel without KVM, an explicit `kvm-arm.mode=none` opt-out, or unavailable
EL2 (for example a Gunyah boot that logs `kvm: HYP mode not available`) skips
with that reason. An unusable `/dev/kvm` or KVM initialization faults fail.
Missing `python3`, or a Python without `ctypes`, skips. The test does not load
modules or switch hypervisors.

Logs are retained under `results/KVM_VCPU_Exit_Validation/run-*` and the
result is `KVM_VCPU_Exit_Validation.res` in the working directory.

| Option | Default | Purpose |
| --- | --- | --- |
| `--timeout` | `30` | Seconds allowed for the guest to reach its final exit |

```sh
./run.sh
./run.sh --timeout 60
```

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
