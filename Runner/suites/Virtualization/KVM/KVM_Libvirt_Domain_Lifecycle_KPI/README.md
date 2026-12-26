# KVM_Libvirt_Domain_Lifecycle_KPI

## Overview

Libvirt domain lifecycle latency: define, start, dominfo, autostart, destroy and undefine round trips with median, min and max.

Level: kpi. Build requirement: base image with libvirt (`virsh`,
`libvirtd` or `virtqemud`), `/dev/kvm` and a guest kernel (optionally a
rootfs). The domain uses direct kernel boot (`<kernel>` and optional
`<initrd>` or a virtio disk), so no network is needed.

## Cases

- warm-up cycles are discarded
- each metric needs SAMPLES verified measurements
- median, min and max in ms are printed and written to results/<run>/kpi_summary.tsv
- goals are optional parameters (0 = none); the measured value is the virsh process round trip on a 10 ms clock

## Parameters

| Option | Environment | Default |
|---|---|---|
| `--uri` | `LV_URI` | `qemu:///system` |
| `--kernel` | `GUEST_KERNEL` | image search paths |
| `--rootfs` | `GUEST_ROOTFS` | image search paths, optional |
| `--cmdline` | `GUEST_CMDLINE` | `console=ttyAMA0 earlycon panic=-1` (plus `root=/dev/vda ro` for a raw disk rootfs) |
| `--samples` | `SAMPLES` | `5` |
| `--warmup` | `WARMUP` | `1` |
| `--max-define-ms` | `MAX_DEFINE_MS` | `0` |
| `--max-start-ms` | `MAX_START_MS` | `0` |
| `--max-destroy-ms` | `MAX_DESTROY_MS` | `0` |
| `--max-undefine-ms` | `MAX_UNDEFINE_MS` | `0` |
| `--mem-mb` | `GUEST_MEM_MB` | `128` |
| `--vcpus` | `GUEST_VCPUS` | `1` |
| `--running-timeout` | `RUNNING_TIMEOUT` | `30` |

Image search paths: `/var/lib/libvirt/images/Image`, `/var/lib/libvirt/boot/Image`,
`/usr/share/qcom-kvm/Image`, `/usr/share/kvm-guest/Image`, `/opt/kvm-guest/Image`
(rootfs: `rootfs.cpio.gz`, `rootfs.img`, `rootfs.ext4` in the same places). A
file named `*.cpio*`, `*initrd*` or `*initramfs*` is passed as initrd, any
other rootfs as a read-only virtio disk. Set the options when the image keeps
the assets elsewhere.

## Standalone usage

Copy the suite and `Runner/utils` to the target and run as root:

```sh
cd Runner/suites/Virtualization/KVM/KVM_Libvirt_Domain_Lifecycle_KPI
./run.sh --kernel /path/to/Image --rootfs /path/to/rootfs.cpio.gz
cat KVM_Libvirt_Domain_Lifecycle_KPI.res
```

The same script, defaults and verdict are used under LAVA. Evidence is kept in
`results/KVM_Libvirt_Domain_Lifecycle_KPI/<run>/` and the console log prints every step, return code and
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
