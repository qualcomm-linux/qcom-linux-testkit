# KVM_Libvirt_Domain_Suspend_Concurrency

## Overview

Several guests with overlapping suspend/resume. Level: concurrency. PRD PR63162. Build requirement: base image with libvirt (`virsh`,
`libvirtd` or `virtqemud`), `/dev/kvm` and a guest kernel; the domain uses
direct kernel boot (no network). It reuses the helpers of `Runner/utils/lib_libvirt.sh`
(guest discovery, domain XML, cleanup) and `Runner/utils/lib_libvirt_state.sh`.

## Cases

- `DOMAINS` guests (capped by MemAvailable) start; guest 1 (the pauser) is suspended and held paused for the whole concurrent phase
- the other guests each run `ROUNDS` suspend/resume cycles in their own process at the same time, under `BG_LOAD` host busy-loop workers
- every worker completes all cycles; the pauser stays paused with frozen vCPU time (SKIP when the guest is idle); every churn guest ends running
- two clients suspend the same guest at once -> paused; two resume it at once -> running
- the pauser resumes and accumulates vCPU time again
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
| `--domains` | `DOMAINS` | `3` |
| `--rounds` | `ROUNDS` | `5` |
| `--frozen-max-ticks` | `FROZEN_MAX_TICKS` | `1` |
| `--bg-load` | `BG_LOAD` | `1` |

The suite SKIPs when MemAvailable cannot hold two guests of `GUEST_MEM_MB` with a factor-two margin.

Image applicability: the suites run on the base image that ships libvirt and KVM
(the same gate as the KVM_Libvirt_Domain_Lifecycle_* suites); an image without
`virsh`, without a reachable libvirt daemon or without `/dev/kvm` (for example a
Gunyah image) SKIPs with that reason. A present but unusable `/dev/kvm` or a
daemon that refuses `virsh` FAILs. Packaging of libvirt in the image recipes was
not traced independently in this series.

## Standalone usage

Copy the suite and `Runner/utils` to the target and run as root:

```sh
cd Runner/suites/Virtualization/KVM/KVM_Libvirt_Domain_Suspend_Concurrency
./run.sh --kernel /path/to/Image
cat KVM_Libvirt_Domain_Suspend_Concurrency.res
```

The same script, defaults and verdict are used under LAVA. Evidence is kept in
`results/KVM_Libvirt_Domain_Suspend_Concurrency/<run>/` and the console log prints every step, return code and
sampled value. Domains are named `tklv-<pid>-<tag>` and are destroyed and
undefined on exit, including on HUP, INT and TERM.

## Result

- PASS: every recorded case passed (SKIP records for cases that cannot be proven are listed).
- FAIL: a churn worker whose suspend or resume is rejected or does not reach its state, a held domain that leaves paused or accumulates vCPU time, an inconsistent state after simultaneous suspends or resumes, a domain not running at the end, a kernel fault line, or an invalid option.
- SKIP: `virsh` missing, libvirt daemon unreachable, `/dev/kvm` absent, or no guest kernel usable.
