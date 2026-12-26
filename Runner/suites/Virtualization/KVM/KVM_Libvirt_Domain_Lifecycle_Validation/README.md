# KVM_Libvirt_Domain_Lifecycle_Validation

## Overview

Functional libvirt domain lifecycle on a KVM host: define, uuid, dominfo, start, autostart on/off, destroy, restart, undefine and negative paths.

Level: functional (14 cases, includes L0 prerequisites). Build requirement: base image with libvirt (`virsh`,
`libvirtd` or `virtqemud`), `/dev/kvm` and a guest kernel (optionally a
rootfs). The domain uses direct kernel boot (`<kernel>` and optional
`<initrd>` or a virtio disk), so no network is needed.

## Cases

- define succeeds
- domuuid equals the XML uuid
- dominfo of the defined domain (Name, UUID, shut off, Autostart disable, Persistent yes)
- redefine with identical XML is idempotent and keeps the uuid
- define of the same name with another uuid is rejected and the original is untouched
- start -> running, domid numeric, still running after HOLD_SEC
- second start of a running domain fails without disturbing it
- autostart on: dominfo Autostart enable and the libvirt autostart link exists (qemu:///system)
- autostart off: dominfo disable and link removed
- destroy -> shut off, dominfo Id "-"
- second destroy fails
- start again after destroy -> running
- undefine -> dominfo fails and the name is absent from list --all
- dominfo/domuuid/start/destroy/undefine/autostart on the absent domain all fail
- no KVM, vGIC or EL2 fault lines in the kernel log added during the run

## Parameters

| Option | Environment | Default |
|---|---|---|
| `--uri` | `LV_URI` | `qemu:///system` |
| `--kernel` | `GUEST_KERNEL` | image search paths |
| `--rootfs` | `GUEST_ROOTFS` | image search paths, optional |
| `--cmdline` | `GUEST_CMDLINE` | `console=ttyAMA0 earlycon panic=-1` (plus `root=/dev/vda ro` for a raw disk rootfs) |
| `--mem-mb` | `GUEST_MEM_MB` | `256` |
| `--vcpus` | `GUEST_VCPUS` | `1` |
| `--running-timeout` | `RUNNING_TIMEOUT` | `30` |
| `--hold-sec` | `HOLD_SEC` | `3` |

Image search paths: `/var/lib/libvirt/images/Image`, `/var/lib/libvirt/boot/Image`,
`/usr/share/qcom-kvm/Image`, `/usr/share/kvm-guest/Image`, `/opt/kvm-guest/Image`
(rootfs: `rootfs.cpio.gz`, `rootfs.img`, `rootfs.ext4` in the same places). A
file named `*.cpio*`, `*initrd*` or `*initramfs*` is passed as initrd, any
other rootfs as a read-only virtio disk. Set the options when the image keeps
the assets elsewhere.

## Standalone usage

Copy the suite and `Runner/utils` to the target and run as root:

```sh
cd Runner/suites/Virtualization/KVM/KVM_Libvirt_Domain_Lifecycle_Validation
./run.sh --kernel /path/to/Image --rootfs /path/to/rootfs.cpio.gz
cat KVM_Libvirt_Domain_Lifecycle_Validation.res
```

The same script, defaults and verdict are used under LAVA. Evidence is kept in
`results/KVM_Libvirt_Domain_Lifecycle_Validation/<run>/` and the console log prints every step, return code and
measured value.

## Result

- PASS: every case above passed.
- FAIL: any lifecycle step, check or measurement failed, or an option is invalid.
- SKIP: `virsh` missing, libvirt daemon not running and unreachable, `/dev/kvm`
  absent (KVM unavailable, for example a Gunyah image), an explicit `--kernel` that is unreadable (without `--kernel`, a synthesized
  spin-loop arm64 Image is the last-resort guest, so a missing image asset is not a SKIP).
- A present but unusable `/dev/kvm` or a daemon that refuses `virsh` is a FAIL.

Domains are named `tklv-<pid>-<tag>` and are destroyed, set to autostart off and
undefined on exit, including on HUP, INT and TERM. Autostart across a reboot is
not covered here: it needs a reset.
