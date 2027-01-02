# KVM_Libvirt_Domain_Suspend_Resume_Validation

## Overview

Functional virsh suspend and resume of a running direct-kernel-boot KVM domain. Level: functional. PRD PR63162. Build requirement: base image with libvirt (`virsh`,
`libvirtd` or `virtqemud`), `/dev/kvm` and a guest kernel; the domain uses
direct kernel boot (no network). It reuses the helpers of `Runner/utils/lib_libvirt.sh`
(guest discovery, domain XML, cleanup) and `Runner/utils/lib_libvirt_state.sh`.

## Cases

- guest running and holding; running baseline of vCPU `utime`+`stime` over `FREEZE_SEC`
- `virsh suspend` -> `domstate` paused (reason printed), `dominfo` paused, same qemu pid
- vCPU thread time frozen while paused (limit `FROZEN_MAX_TICKS`), thread count unchanged
- `virsh list` shows the paused domain as paused
- a second suspend leaves it paused
- `virsh resume` -> running, vCPU time accumulates again (`MIN_RUN_TICKS`)
- resume of a running domain leaves it running (the rc is logged, not asserted)
- destroy of a paused domain -> shut off and the qemu pid exits
- no KVM/vGIC/EL2 fault lines in the kernel log added during the run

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
| `--freeze-sec` | `FREEZE_SEC` | `3` |
| `--frozen-max-ticks` | `FROZEN_MAX_TICKS` | `1` |
| `--min-run-ticks` | `MIN_RUN_TICKS` | `1` |

The vCPU threads are the qemu tasks named `CPU n/KVM` (libvirt starts qemu with
`debug-threads=on`). Their CPU time is read from `/proc/<qemu pid>/task/<tid>/stat`
(utime and stime, clock ticks). A paused vCPU is not scheduled, so it adds no
time; the one-tick limit absorbs the accounting tick at the pause edge.

An idle guest (for example a guest kernel parked in WFI) adds no time even while
running, so the frozen-time and resumed-accumulation checks have no baseline.
Those two checks are then recorded as SKIP with that reason and the other cases
still decide the verdict. Pass a guest that burns CPU with `--kernel` to enable them.

Image applicability: the suites run on the base image that ships libvirt and KVM
(the same gate as the KVM_Libvirt_Domain_Lifecycle_* suites); an image without
`virsh`, without a reachable libvirt daemon or without `/dev/kvm` (for example a
Gunyah image) SKIPs with that reason. A present but unusable `/dev/kvm` or a
daemon that refuses `virsh` FAILs. Packaging of libvirt in the image recipes was
not traced independently in this series.

## Standalone usage

Copy the suite and `Runner/utils` to the target and run as root:

```sh
cd Runner/suites/Virtualization/KVM/KVM_Libvirt_Domain_Suspend_Resume_Validation
./run.sh --kernel /path/to/Image
cat KVM_Libvirt_Domain_Suspend_Resume_Validation.res
```

The same script, defaults and verdict are used under LAVA. Evidence is kept in
`results/KVM_Libvirt_Domain_Suspend_Resume_Validation/<run>/` and the console log prints every step, return code and
sampled value. Domains are named `tklv-<pid>-<tag>` and are destroyed and
undefined on exit, including on HUP, INT and TERM.

## Result

- PASS: every recorded case passed (SKIP records for cases that cannot be proven are listed).
- FAIL: a wrong state, a frozen-time mismatch, a wrong thread count or a kernel fault line, or an invalid option.
- SKIP: `virsh` missing, libvirt daemon unreachable, `/dev/kvm` absent, or no guest kernel usable.
