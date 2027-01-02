# KVM_Libvirt_Domain_VCPU_Thread_Validation

## Overview

Host thread view of guest vCPUs. Level: functional. PRD PR63162. Build requirement: base image with libvirt (`virsh`,
`libvirtd` or `virtqemud`), `/dev/kvm` and a guest kernel; the domain uses
direct kernel boot (no network). It reuses the helpers of `Runner/utils/lib_libvirt.sh`
(guest discovery, domain XML, cleanup) and `Runner/utils/lib_libvirt_state.sh`.

## Cases

- per vCPU count in `VCPU_LIST` (default `1 2`): exactly one `CPU n/KVM` task per vCPU in `/proc/<qemu pid>/task`, indexes 0..n-1
- `dominfo` CPU(s), `vcpucount --live --current` and `vcpuinfo` agree with the thread count
- `ps -T` view agrees when the image's `ps` supports `-T` (otherwise logged)
- the same thread ids and names after suspend/resume
- after destroy the qemu process and its vCPU threads are gone
- no KVM/vGIC/EL2 fault lines in the kernel log added during the run

A vCPU count above the number of host CPUs is skipped with the count printed.
vCPU hotplug (`setvcpus`) is not covered: the arm64 virt machine does not support it.

## Parameters

| Option | Environment | Default |
|---|---|---|
| `--uri` | `LV_URI` | `qemu:///system` |
| `--kernel` | `GUEST_KERNEL` | image search paths, host /boot, then the built-in stub Image (delay loop, powers off on the QEMU power button) |
| `--rootfs` | `GUEST_ROOTFS` | image search paths, optional |
| `--cmdline` | `GUEST_CMDLINE` | `console=ttyAMA0 earlycon panic=-1` |
| `--mem-mb` | `GUEST_MEM_MB` | `128` |
| `--vcpus` | `GUEST_VCPUS` | `1` |
| `--running-timeout` | `RUNNING_TIMEOUT` | `30` |
| `--hold-sec` | `HOLD_SEC` | `2` |
| `--vcpu-list` | `VCPU_LIST` | `1 2` |


Image applicability: the suites run on the base image that ships libvirt and KVM
(the same gate as the KVM_Libvirt_Domain_Lifecycle_* suites); an image without
`virsh`, without a reachable libvirt daemon or without `/dev/kvm` (for example a
Gunyah image) SKIPs with that reason. A present but unusable `/dev/kvm` or a
daemon that refuses `virsh` FAILs. Packaging of libvirt in the image recipes was
not traced independently in this series.

## Standalone usage

Copy the suite and `Runner/utils` to the target and run as root:

```sh
cd Runner/suites/Virtualization/KVM/KVM_Libvirt_Domain_VCPU_Thread_Validation
./run.sh --kernel /path/to/Image
cat KVM_Libvirt_Domain_VCPU_Thread_Validation.res
```

The same script, defaults and verdict are used under LAVA. Evidence is kept in
`results/KVM_Libvirt_Domain_VCPU_Thread_Validation/<run>/` and the console log prints every step, return code and
sampled value. Domains are named `tklv-<pid>-<tag>` and are destroyed and
undefined on exit, including on HUP, INT and TERM.

## Result

- PASS: every recorded case passed (SKIP records for cases that cannot be proven are listed).
- FAIL: a wrong vCPU thread count or name, vCPU threads changed over suspend/resume or a suspend/resume that did not complete, vCPU threads alive after destroy, a kernel fault line, or an invalid option.
- SKIP: `virsh` missing, libvirt daemon unreachable, `/dev/kvm` absent, or no guest kernel usable.
