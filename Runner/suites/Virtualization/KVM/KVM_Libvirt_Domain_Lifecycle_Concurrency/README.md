# KVM_Libvirt_Domain_Lifecycle_Concurrency

## Overview

Concurrent libvirt domain lifecycle: N clients define, start, toggle autostart, destroy and undefine their own domains at the same time, plus a start race on one domain, idle and under host CPU load.

Level: concurrency. Build requirement: base image with libvirt (`virsh`,
`libvirtd` or `virtqemud`), `/dev/kvm` and a guest kernel (optionally a
rootfs). The domain uses direct kernel boot (`<kernel>` and optional
`<initrd>` or a virtio disk), so no network is needed.

## Cases

- every phase runs all clients at once and waits for every PID
- each domain keeps its own uuid
- all guests run with distinct domain ids
- destroying one guest leaves the others running
- N simultaneous starts of one domain: exactly one succeeds
- the same cycle repeats under busy-loop host load
- no KVM/vGIC/EL2 faults in the kernel log

## Parameters

| Option | Environment | Default |
|---|---|---|
| `--uri` | `LV_URI` | `qemu:///system` |
| `--kernel` | `GUEST_KERNEL` | image search paths |
| `--rootfs` | `GUEST_ROOTFS` | image search paths, optional |
| `--cmdline` | `GUEST_CMDLINE` | `console=ttyAMA0 earlycon panic=-1` (plus `root=/dev/vda ro` for a raw disk rootfs) |
| `--clients` | `CLIENTS` | `0` |
| `--load-workers` | `LOAD_WORKERS` | `0` |
| `--mem-mb` | `GUEST_MEM_MB` | `128` |
| `--vcpus` | `GUEST_VCPUS` | `1` |
| `--running-timeout` | `RUNNING_TIMEOUT` | `30` |
| `--hold-sec` | `HOLD_SEC` | `2` |

Image search paths: `/var/lib/libvirt/images/Image`, `/var/lib/libvirt/boot/Image`,
`/usr/share/qcom-kvm/Image`, `/usr/share/kvm-guest/Image`, `/opt/kvm-guest/Image`
(rootfs: `rootfs.cpio.gz`, `rootfs.img`, `rootfs.ext4` in the same places). A
file named `*.cpio*`, `*initrd*` or `*initramfs*` is passed as initrd, any
other rootfs as a read-only virtio disk. Set the options when the image keeps
the assets elsewhere.

## Standalone usage

Copy the suite and `Runner/utils` to the target and run as root:

```sh
cd Runner/suites/Virtualization/KVM/KVM_Libvirt_Domain_Lifecycle_Concurrency
./run.sh --kernel /path/to/Image --rootfs /path/to/rootfs.cpio.gz
cat KVM_Libvirt_Domain_Lifecycle_Concurrency.res
```

The same script, defaults and verdict are used under LAVA. Evidence is kept in
`results/KVM_Libvirt_Domain_Lifecycle_Concurrency/<run>/` and the console log prints every step, return code and
measured value.

## Result

- PASS: every case above passed.
- FAIL: any lifecycle step, check or measurement failed, or an option is invalid.
- SKIP: `virsh` missing, libvirt daemon not running and unreachable, `/dev/kvm`
  absent (KVM unavailable, for example a Gunyah image), an explicit `--kernel` that is unreadable (without `--kernel`, a synthesized
  spin-loop arm64 Image is the last-resort guest, so a missing image asset is not a SKIP), fewer than two clients possible (nproc).
- A present but unusable `/dev/kvm` or a daemon that refuses `virsh` is a FAIL.

Domains are named `tklv-<pid>-<tag>` and are destroyed, set to autostart off and
undefined on exit, including on HUP, INT and TERM. Autostart across a reboot is
not covered here: it needs a reset.
