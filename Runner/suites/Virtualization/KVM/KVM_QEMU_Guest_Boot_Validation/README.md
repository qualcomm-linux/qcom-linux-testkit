# KVM_QEMU_Guest_Boot_Validation

Base and overlay images (both ship qemu, see Image applicability): functional
validation that a QEMU/KVM guest boots to userspace with the requested vCPUs
and is usable over its virtio console (PRD PR63162, virtio console inside the
guest). The guest is a direct-boot VM running the host kernel image with a
small initramfs built on the fly from the host busybox (the same guest as
KVM_QEMU_Guest_Sharing_Network_Validation, `tk_mode=boot` of its init), so no
guest asset is staged.

One guest boot per entry of `--vcpus` (default `1 2 max`, `max` = online host
CPUs; a count above that is a parameter error). QEMU runs with
`-smp N`, the kernel console on the PL011 serial (`-serial file:`) and a
`virtconsole` on `virtio-serial-pci` whose `pipe` chardev the host drives
through two FIFOs. Each boot records:

| Check | PASS when |
|---|---|
| ready | the guest init prints `TK_READY vcpus=.. online=.. kernel=.. uptime=..` on hvc0 within `--guest-timeout`; the time from the QEMU start (host monotonic clock) is printed as `[KPI] kvm_guest_ready ... ready_ms=..` |
| vcpus | `vcpus` (processors in the guest /proc/cpuinfo) equals N and the online mask is `0-(N-1)` |
| kernel | the guest reports a release; when the staged image embeds the running release, it must be that release |
| command | `echo "TK_CMD n=<nonce> $((6 * 7))"` sent over the virtio console is answered with `TK_CMD n=<nonce> 42` (the console echo shows the unevaluated text, so only a running shell produces 42) |
| shutdown | after `poweroff -f` QEMU exits with status 0, the guest kernel printed `reboot: Power down` (PSCI SYSTEM_OFF) and no `Kernel panic` |

A host kernel KVM error or a fault block attributed to kvm/vgic in the run
window is a FAIL. Every boot prints its whole virtio console and the key kernel
console lines (Linux version, smp bring-up, psci, init, power down) tagged
`[hvc0 N]` / `[ttyAMA0 N]`; a failed boot also prints the kernel console
tail, the QEMU output and the host kernel log of the run window.

SKIP (whole run): no qemu-system-aarch64, or QEMU without virtio-serial-pci or
virtconsole; no guest kernel image (a unified kernel image under
/boot/EFI/Linux is used through its .linux section); no busybox, or an applet
the init needs that neither busybox nor the host provides; the guest kernel
config lacks initramfs, devtmpfs, PCI generic host, virtio-pci, PL011 console
or the virtio console (`CONFIG_VIRTIO_CONSOLE`, or its module staged from the
running kernel). Without `/dev/kvm` the run SKIPs only when the kernel reports
no EL2 (`kvm [1]: HYP mode not available`), KVM disabled on the command line
(`kvm-arm.mode=none`), or a kernel built without KVM, and it names that line,
because a TCG guest is not KVM coverage. It also SKIPs, saying KVM
availability could not be established, when the kernel log no longer reaches
the boot start and no journal boot log is readable, or the kernel log is
unreadable. `--allow-tcg` (or `ALLOW_TCG=1`) runs TCG guests on purpose in
these cases. A KVM-enabled kernel without `/dev/kvm` (KVM failed to
initialize, or no opt-out line in a complete boot log) is a FAIL naming the
kernel line, and so is a `/dev/kvm` that exists but is not usable.

Scope note: the upstream test-definitions kvm-guest test drives kvmtool
(`lkvm --console virtio`) through socat. kvmtool and socat are not packaged in
meta-qcom or meta-qcom-distro, so the packaged VMM, QEMU, carries the same
scenario; the FIFO pair of the QEMU pipe chardev replaces the pty.

## Image applicability

From packaging (meta-qcom-distro 330e65ed):

| Image | qemu | Verdict |
|---|---|---|
| base, overlay, RT (qcom-distro) | shipped | runs; SKIP without /dev/kvm only when KVM is not available (no EL2, kvm-arm.mode=none, no KVM in the kernel) or cannot be established from the boot log, see above |
| Debian trixie console (qcom-deb-images) | not shipped | not applicable: SKIP at the qemu check |
| Ubuntu resolute IoT server (qcom-distro-images) | not shipped | not applicable, as Debian |
| CentOS Stream 10 console (rpm-images kiwi) | not shipped | not applicable, as Debian |

* `conf/distro/include/qcom-base.inc` line 28 adds DISTRO_FEATURES
  `virtualization` (https://github.com/qualcomm-linux/meta-qcom-distro/blob/330e65edac8a1bf652fa56435ba6de53128d28e2/conf/distro/include/qcom-base.inc#L28).
* `recipes-products/images/qcom-console-image.bb` line 14 (required by
  `qcom-multimedia-image.bb` and, through it, the proprietary image) installs
  `packagegroup-qcom-virtualization` with that feature
  (https://github.com/qualcomm-linux/meta-qcom-distro/blob/330e65edac8a1bf652fa56435ba6de53128d28e2/recipes-products/images/qcom-console-image.bb#L14), which pulls
  `qemu swtpm` on aarch64
  (https://github.com/qualcomm-linux/meta-qcom-distro/blob/330e65edac8a1bf652fa56435ba6de53128d28e2/recipes-products/packagegroups/packagegroup-qcom-virtualization.bb#L12-L16).
* Guest kernel features (qcom-next arm64 defconfig, merged with prune.config,
  qcom.config and the hardening fragment by linux-qcom-next): `CONFIG_VIRTIO_CONSOLE=y`,
  `CONFIG_VIRTIO_PCI=y`, `CONFIG_PCI_HOST_GENERIC=y`,
  `CONFIG_SERIAL_AMBA_PL011_CONSOLE=y`, `CONFIG_IKCONFIG_PROC=y`; no fragment
  turns them off.
* Native distros: no apt action of the Debian rootfs recipe installs qemu or
  busybox
  (https://github.com/qualcomm-linux/qcom-deb-images/blob/3af703d9b324f9e6e82500e02ab21c5828a65321/debos-recipes/qualcomm-linux-debian-rootfs.yaml#L506-L511),
  the Ubuntu server package manifest lists neither
  (https://github.com/qualcomm-linux/qcom-distro-images/blob/507a873b4426808ee64be6e492863f0d7d295e68/config/resolute/iot/package-manifest-server.json),
  and neither does the CentOS kiwi package list
  (https://github.com/qualcomm-linux/rpm-images/blob/c08337c6f90ecc0106475c67757126cd9ad12389/kiwi/config.xml).
  The suite YAML declares `os: openembedded`.
* KVM itself: a board whose firmware starts the kernel without EL2 prints
  `kvm [1]: HYP mode not available` and has no `/dev/kvm`; the suite then SKIPs.

## Standalone usage

```
./run.sh [--vcpus "1 2 max"] [--kernel FILE] [--busybox FILE] [--mem 512]
         [--guest-timeout 120] [--outdir DIR] [--res-file FILE] [--allow-tcg]
```

Run as root. The LAVA YAML params carry the same names and defaults
(`VCPUS`, `KERNEL`, `BUSYBOX`, `MEM`, `GUEST_TIMEOUT`). Evidence (virtio
console and kernel console of each boot, QEMU output, host kernel log window)
is kept in `results/KVM_QEMU_Guest_Boot_Validation` (or `--outdir`), which
also holds the guest work directory while the run lasts. QEMU, the console
reader and the work directory are removed on exit and on HUP/INT/TERM.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
