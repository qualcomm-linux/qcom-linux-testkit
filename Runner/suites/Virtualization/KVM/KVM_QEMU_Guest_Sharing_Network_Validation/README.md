# KVM_QEMU_Guest_Sharing_Network_Validation

Base and overlay images (both ship qemu, see Image applicability): functional
validation of host/guest sharing and networking with a
QEMU direct-boot guest (PRD FR99728). The guest runs the host kernel image with
a small initramfs built on the fly from the host busybox, so the guest kernel
must build in the needed drivers (a missing one SKIPs that transport and names
the symbol). Each transport adds its own result record to one `.res`.

| Transport | What is checked |
|---|---|
| `9p` | `-virtfs local,security_model=none`: guest mounts virtio-9p, reads a host file and its sha256, writes a token file and a copy; host verifies both |
| `virtiofs` | virtiofsd + `vhost-user-fs-pci` with a shared memfd backend, same payload checks |
| `libvirt` | transient libvirt domain with `<filesystem><driver type='virtiofs'/>`, same payload checks |
| `network` | host `tap0` with an address, guest `virtio-net-pci`; ping guest->host and host->guest |

FAIL: sha256 mismatch, guest write not seen on host, mount failure, guest not
booting when its kernel config has the features, no ping reply, host kernel
fault block attributed to kvm/vhost/virtio/9p/fuse/tun.
SKIP (per transport): no qemu-system-aarch64, kernel image (a unified kernel image under /boot/EFI/Linux is used through its .linux section), busybox (an applet it lacks is taken from the host binary of that name;
the initramfs is written as an uncompressed newc archive, so no cpio or gzip
is needed); no virtio-9p/vhost-user-fs/virtio-net device in QEMU; no virtiofsd;
no virsh or unreachable `qemu:///system`; no `/dev/net/tun`; `tap0` already
owned by another component (use `--tap-if`); guest kernel lacks a needed driver (built in, or a module of the running kernel that the initramfs stages: 9pnet, 9pnet_virtio, 9p, fuse, virtiofs, virtio_net; modules are staged only without --kernel).
A KVM host uses `-cpu host`. Without `/dev/kvm` every transport SKIPs and names the kernel line (for example `kvm [1]: HYP mode not available`), because a TCG guest is not KVM coverage; `--allow-tcg` (or `ALLOW_TCG=1`) runs TCG guests on purpose. A `/dev/kvm` that exists but is not a usable character device is a FAIL.

## Image applicability

From packaging (meta-qcom-distro 6e214da9, meta-qcom 57fe715f):

| Image | qemu (virtfs) | libvirt, virsh | virtiofsd | Verdict |
|---|---|---|---|---|
| base, overlay, RT (qcom-distro) | shipped | shipped | not shipped | 9p and network run; virtiofs and libvirt SKIP (no virtiofsd) |
| Debian trixie console (qcom-deb-images) | not shipped | not shipped | not shipped | not applicable: every transport SKIPs at the qemu check |
| Ubuntu resolute IoT server (qcom-distro-images) | not shipped | not shipped | not shipped | not applicable, as Debian |
| CentOS Stream 10 console (rpm-images kiwi) | not shipped | not shipped | not shipped | not applicable, as Debian |

* `conf/distro/include/qcom-base.inc` sets DISTRO_FEATURES `virtualization` and
  `PACKAGECONFIG:append:pn-qemu = " pixman virtfs vnc-jpeg vnc-sasl"`.
* `recipes-products/images/qcom-console-image.bb` (required by
  `qcom-multimedia-image.bb` and, through it, the proprietary image) installs
  `packagegroup-qcom-virtualization`: `libvirt libvirt-libvirtd libvirt-virsh`, plus
  `qemu swtpm` on aarch64.
* No recipe or packagegroup in meta-qcom-distro or meta-qcom provides virtiofsd,
  so the virtio-fs transports SKIP by design until an image ships it.
* Native distros: no apt action of the Debian rootfs recipe installs qemu,
  libvirt, virtiofsd or busybox
  (https://github.com/qualcomm-linux/qcom-deb-images/blob/3af703d9b324f9e6e82500e02ab21c5828a65321/debos-recipes/qualcomm-linux-debian-rootfs.yaml#L506-L511),
  the Ubuntu server package manifest lists none of them
  (https://github.com/qualcomm-linux/qcom-distro-images/blob/507a873b4426808ee64be6e492863f0d7d295e68/config/resolute/iot/package-manifest-server.json),
  and neither does the CentOS kiwi package list
  (https://github.com/qualcomm-linux/rpm-images/blob/c08337c6f90ecc0106475c67757126cd9ad12389/kiwi/config.xml).
  The suite YAMLs declare `os: openembedded`.
* KVM itself: a board whose firmware starts the kernel without EL2 prints
  `kvm [1]: HYP mode not available` and has no `/dev/kvm`; the suites then
  SKIP. The Debian flash has no FIT DTB with the `el2kvm` configuration, so
  most boards boot EL1 there even with QEMU installed.

## Standalone usage

```
./run.sh [--transports "9p virtiofs libvirt network"] [--kernel FILE]
         [--busybox FILE] [--mem 512] [--payload-kb 1024]
         [--guest-timeout 120] [--tap-if tap0] [--host-ip 192.168.77.1]
         [--guest-ip 192.168.77.2] [--ping-min-replies 1] [--outdir DIR]
         [--res-file FILE]
```

Run as root. The LAVA YAML params carry the same names and defaults
(`TRANSPORTS`, `KERNEL`, `BUSYBOX`, `MEM`, `PAYLOAD_KB`, `GUEST_TIMEOUT`,
`TAP_IF`, `HOST_IP`, `GUEST_IP`, `PING_MIN_REPLIES`). Evidence (guest console
logs, QEMU output, ping output, kernel log window) is kept in
`results/KVM_QEMU_Guest_Sharing_Network_Validation` (or `--outdir`), which also
holds the guest work directory while the run lasts. On FAIL the host kernel
log of the run window is printed. The tap interface, QEMU, virtiofsd, libvirt
domain and the work directory are removed on exit and on HUP/INT/TERM.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
