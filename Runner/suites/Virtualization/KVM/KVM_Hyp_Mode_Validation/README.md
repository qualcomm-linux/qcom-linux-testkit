# KVM_Hyp_Mode_Validation

Functional suite for the firmware handover to KVM on arm64. The kernel
logs the exception level the CPUs entered at (`hyp_mode_check()`,
`arch/arm64/kernel/smp.c`) and how KVM came up (`kvm_arm_init()`,
`arch/arm64/kvm/arm.c`). This suite checks that the two agree with each
other, with `kvm-arm.mode` on the command line and with `/dev/kvm`:

| Handover | Required |
|---|---|
| EL1 entry (for example a hypervisor that keeps EL2), with or without `kvm-arm.mode=none` | `kvm [N]: HYP mode not available`, no init line, no `/dev/kvm` |
| EL2 entry, `kvm-arm.mode=none` | `kvm [N]: KVM disabled from command line`, no init line, no `/dev/kvm` |
| EL2 entry, `kvm-arm.mode=protected` | one `Protected nVHE/hVHE mode initialized successfully` line |
| EL2 entry, `kvm-arm.mode=nvhe` | one `Hyp nVHE` (or `Hyp hVHE`) `mode initialized successfully` line |
| EL2 entry, `kvm-arm.mode=nested` | one `VHE` line, `VHE+NV2` when the CPU has FEAT_NV2 (without it KVM warns and runs plain VHE) |
| EL2 entry, default | one `VHE mode initialized successfully` line, or `Hyp nVHE` on a CPU without VHE (warned); `Hyp hVHE` too with `arm64_sw.hvhe=1` |

At EL2 entry `/dev/kvm` must also be a character device that opens
read/write, and the init task must log no `kvm [N]:` error line (error,
fail, invalid, cannot, unable, can't, `No vgic maintenance irq`, `GICH not
present`, `GICv5 LPI domain unavailable`, giving up, requires,
`Undefined`). The init task is the `N` of the init line:
`kvm_info()`/`kvm_err()` print the caller's pid. Error lines from other pids
come from guests that other suites ran in the same boot; they are printed as
a warning and do not judge the handover.
`kvm_arm_init()` checks the HYP mode before `kvm-arm.mode=none`, so an EL1
entry logs the HYP line in both cases. The kernel accepts both
`kvm-arm.mode` and `kvm_arm.mode`, and the suite reads both.
`--expected-mode` (YAML `KVM_EXPECTED_MODE`: `vhe`, `vhe-nv2`, `nvhe`, `hvhe`,
`protected`, `unavailable`) turns the accepted mode into the exact
contract of the job's firmware and command line (`vhe-nv2` also requires
the `+NV2` suffix, for jobs that boot `kvm-arm.mode=nested` on a FEAT_NV2
CPU). The default EL2 row
accepts nVHE because Linux has no runtime VHE-capability signal once it runs
in nVHE; on a board known to support VHE, set `KVM_EXPECTED_MODE=vhe` to
catch a fallback to nVHE. An inconsistent entry level
(`CPUs started in inconsistent modes`) is FAIL.

Run the suite as root, or as a member of the group that owns `/dev/kvm`: at
EL2 entry it opens `/dev/kvm` read/write.

```sh
cd Runner/suites/Virtualization/KVM/KVM_Hyp_Mode_Validation
./run.sh [--expected-mode vhe|vhe-nv2|nvhe|hvhe|protected|unavailable]
cat KVM_Hyp_Mode_Validation.res
```

The boot log comes from `kernel_boot_log_capture` (the kernel journal of
the boot, else `dmesg`) and must reach the boot banner. The entry-mode and
`kvm [N]:` lines are printed.

## Related suites

`Kernel/Baseport/Multi_Core_Boot_Validation` checks the boot CPU and the
CPUs brought up; `KVM_Driver`, `KVM_Infra`
and `KVM_Runtime_Validation` exercise `/dev/kvm` and guests;
`OPTEE_Native_Validation` and the `MinkIPC_*` suites cover the TEE handover
(QTEE images expose no OP-TEE). A per-job contract on the exception level
every CPU started at, and on the PSCI CPU PM domain mode, is not in the
testkit yet; this suite only FAILs when the CPUs started in inconsistent
modes.

## Image applicability

Traced at meta-qcom 86333f14 and meta-qcom-distro 330e65e: the linux-qcom
kernels build the arm64 `defconfig` (`CONFIG_VIRTUALIZATION=y`,
`CONFIG_KVM=y`). The entry level is the firmware's choice, read from the
boot log at run time: firmware that keeps EL2 for its own hypervisor hands
over at EL1 and is judged on the EL1 row, an EL2 handover (the
`KVM_EL2_DTB` flow) on an EL2 row. A kernel without `CONFIG_KVM` and no KVM
line is SKIP.

| Image | Verdict |
|---|---|
| base, overlay, debug, RT | runs |
| debian, ubuntu, centos | runs |

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
