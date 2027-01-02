# KVM_Libvirt_Domain_Suspend_Resume_Stability

## Overview

Repeated suspend/resume of one running guest. Level: stability. PRD PR63162. Build requirement: base image with libvirt (`virsh`,
`libvirtd` or `virtqemud`), `/dev/kvm` and a guest kernel; the domain uses
direct kernel boot (no network). It reuses the helpers of `Runner/utils/lib_libvirt.sh`
(guest discovery, domain XML, cleanup) and `Runner/utils/lib_libvirt_state.sh`.

## Cases

- every iteration: suspend -> paused, `virsh list` paused, optional paused window with vCPU time frozen (`PAUSE_SEC`, only when the running guest burns CPU, otherwise a SKIP), resume -> running, same qemu pid, vCPU thread count unchanged
- resource health: qemu fd and thread counts stay within `FD_SLACK` and `THREAD_SLACK` of the first iteration; VmRSS growth is reported and judged only when `RSS_LEAK_KB` > 0
- per-iteration table (suspend ms, resume ms, paused ticks, fds, threads, RSS, MemAvailable) and suspend/resume latency median/min/max on the console
- first failing iteration is reported; no KVM/vGIC/EL2 faults in the kernel log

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
| `--iterations` | `ITERATIONS` | `10` |
| `--duration` | `DURATION` | `0` (seconds, replaces iterations when > 0) |
| `--pause-sec` | `PAUSE_SEC` | `1` |
| `--frozen-max-ticks` | `FROZEN_MAX_TICKS` | `1` |
| `--fd-slack` | `FD_SLACK` | `8` |
| `--thread-slack` | `THREAD_SLACK` | `8` |
| `--rss-leak-kb` | `RSS_LEAK_KB` | `0` (report only) |

The slacks are initial values chosen to catch growth per cycle, not measured limits; the table printed on every run gives the data to tune them.

Image applicability: the suites run on the base image that ships libvirt and KVM
(the same gate as the KVM_Libvirt_Domain_Lifecycle_* suites); an image without
`virsh`, without a reachable libvirt daemon or without `/dev/kvm` (for example a
Gunyah image) SKIPs with that reason. A present but unusable `/dev/kvm` or a
daemon that refuses `virsh` FAILs. Packaging of libvirt in the image recipes was
not traced independently in this series.

## Standalone usage

Copy the suite and `Runner/utils` to the target and run as root:

```sh
cd Runner/suites/Virtualization/KVM/KVM_Libvirt_Domain_Suspend_Resume_Stability
./run.sh --kernel /path/to/Image
cat KVM_Libvirt_Domain_Suspend_Resume_Stability.res
```

The same script, defaults and verdict are used under LAVA. Evidence is kept in
`results/KVM_Libvirt_Domain_Suspend_Resume_Stability/<run>/` and the console log prints every step, return code and
sampled value. Domains are named `tklv-<pid>-<tag>` and are destroyed and
undefined on exit, including on HUP, INT and TERM.

## Result

- PASS: every recorded case passed (SKIP records for cases that cannot be proven are listed).
- FAIL: an iteration whose suspend or resume is rejected or does not reach its state, vCPU time accumulated while paused, a qemu pid or vCPU thread change, fd, thread or RSS growth past its bound, a domain not running at the end, a kernel fault line, or an invalid option.
- SKIP: `virsh` missing, libvirt daemon unreachable, `/dev/kvm` absent, or no guest kernel usable.
