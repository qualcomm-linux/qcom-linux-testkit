# KVM_QEMU_Guest_Preempt_Model_Validation

Launches a guest kernel as a QEMU/KVM guest and checks which build, and which
preemption model, the guest runs. The guest kernel is `--guest-kernel`
(`GUEST_KERNEL`): a raw arm64 Image or a unified kernel image (UKI), whose
`.linux` section is booted. By default it is the host kernel, found under
`/boot` (Image, ostree or UKI).

The guest is the direct-boot guest of `KVM_QEMU_Guest_Boot_Validation`:
- the busybox initramfs from `kvm_guest_build_initrd`, in `tk_mode=boot`;
- a ready line and an interactive shell on the virtio console `hvc0`;
- the kernel console on a PL011 file.

Staging, accelerator choice and the console helpers come from
`lib_kvm_guest.sh`. This suite adds only the preemption-model checks, in
`lib_kvm_rt.sh`.

## Cases

| Case | PASS | FAIL | SKIP |
|---|---|---|---|
| launch | the guest prints `TK_READY` on `hvc0` within `GUEST_TIMEOUT` | no ready line, or QEMU exits first (kernel console tail, QEMU output and host kernel log printed) | - |
| identity | `uname -r` and `uname -v`, read from the guest shell, equal the `Linux version <release> (...) <version>` banner of the staged image | they differ from the banner | - (a compressed image has no banner: logged, not compared) |
| rt | the guest `uname -v` says `PREEMPT_RT`, and `/sys/kernel/realtime` is `1` when the kernel has that attribute | a `PREEMPT_RT` banner but a non-RT guest, or `/sys/kernel/realtime` present and not `1` | the guest build is not real-time: the guest `uname -v` and its model are printed. A non-RT guest never passes this case |

The guest then runs `poweroff -f`. A guest that does not stop cleanly is a FAIL:
- QEMU must exit 0;
- the guest must print `reboot: Power down`;
- no `Kernel panic`.

A KVM error or an attributed fault block in the host kernel log window is a
FAIL.

The suite also prints `GUEST_IDENTITY release=.. model=.. version=..`, which
`KVM_QEMU_Guest_Preempt_Model_Stability` compares across launches.

Suite-level SKIP:
- no `qemu-system-aarch64`, or no virtio console device in it;
- no busybox;
- no guest kernel found;
- `/dev/kvm` missing (the board boots without EL2: `kvm [1]: HYP mode not available`);
- a host-kernel guest whose config lacks a needed symbol.

Suite-level FAIL:
- an explicit `--guest-kernel` or `--busybox` path that is not usable;
- `/dev/kvm` missing on a boot whose kernel should provide KVM (KVM enabled,
  started at EL2, no opt-out in the boot log), or present but not a usable
  character device;
- an unknown option.

## Image applicability

From packaging (meta-qcom-distro 330e65ed):

| Image | qemu | Guest kernel by default | Expected |
|---|---|---|---|
| Yocto base, overlay, debug, catchall (`qcom-distro`) | shipped | host kernel, not real-time | launch and identity PASS, rt SKIP (guest `uname -v` without `PREEMPT_RT`) |
| Yocto RT (`qcom-distro_linux-qcom-rt-6.18`) | shipped | host kernel, `PREEMPT_RT` | launch, identity and rt PASS |
| Any image with `--guest-kernel <linux-qcom-rt Image or UKI>` | as above | that RT build | launch, identity and rt PASS |
| Debian, Ubuntu, CentOS | not shipped | - | SKIP: qemu-system binary is not installed |

- `conf/distro/include/qcom-base.inc` line 28 adds the DISTRO_FEATURE `virtualization`; every qcom-distro flavour (qcom-distro, selinux, sota, catchall) requires it.
- `recipes-products/images/qcom-console-image.bb` line 14 then installs `packagegroup-qcom-virtualization`, whose `RDEPENDS:${PN}:append:aarch64` lists `qemu` (lines 12-16).
- The real-time kernel comes only from the `linux-qcom-rt` provider (meta-qcom `ci/linux-qcom-rt-6.18.yml`). In the qcom-next kernel `CONFIG_PREEMPT_RT` is set only by the opt-in fragment `arch/arm64/configs/rt.config`.
- The native images install no qemu: qcom-deb-images `debos-recipes/qualcomm-linux-debian-rootfs.yaml`, the qcom-distro-images `resolute/iot` server manifest and the rpm-images `kiwi/config.xml`.

## Usage

```
./run.sh [--guest-kernel FILE] [--vcpus N|max] [--mem MiB] [--busybox FILE]
         [--guest-timeout S] [--outdir DIR] [--res-file FILE] [--allow-tcg]
```

LAVA parameters: `GUEST_KERNEL` (empty = host kernel), `VCPUS` (2), `MEM`
(512), `GUEST_TIMEOUT` (120).

Evidence is printed to the console:
- the QEMU command;
- the image banner;
- the guest `uname` and `/sys/kernel/realtime` answers;
- the whole virtio console and the key kernel console lines;
- on FAIL, the kernel console tail and the host kernel log.

Copies are kept under `results/`.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
