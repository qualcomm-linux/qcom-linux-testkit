# KVM_QEMU_Guest_Sharing_Network_Validation

Base image functional validation of host/guest sharing and networking with a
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
SKIP (per transport): no qemu-system-aarch64, kernel image (a unified kernel image under /boot/EFI/Linux is used through its .linux section), busybox (or applet),
cpio/gzip; no virtio-9p/vhost-user-fs/virtio-net device in QEMU; no virtiofsd;
no virsh or unreachable `qemu:///system`; no `/dev/net/tun`; `tap0` already
owned by another component (use `--tap-if`); guest kernel lacks a needed driver (built in, or a module of the running kernel that the initramfs stages: 9pnet, 9pnet_virtio, 9p, fuse, virtiofs, virtio_net; modules are staged only without --kernel).
A KVM host uses `-cpu host`; without `/dev/kvm` guests run with TCG.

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
`results/KVM_QEMU_Guest_Sharing_Network_Validation`. The tap interface, QEMU,
virtiofsd, libvirt domain and temporary files are removed on exit and on
HUP/INT/TERM.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
