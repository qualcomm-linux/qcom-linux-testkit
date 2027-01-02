# KVM_Kvmtool_Guest_Validation

## Overview

Sanity validation of kvmtool guests: boot a minimal guest kernel under lkvm, check the serial console banner, that the guest kernel brings up exactly the requested number of vCPUs, and that lkvm stop ends it without signals.

Level: functional. Build requirement: `/dev/kvm`, `lkvm` (kvmtool) and a guest
kernel `Image` on a Yocto base or overlay image. No image ships kvmtool
(`packagegroup-qcom-virtualization` has no kvmtool): `lkvm` is staged by the
LAVA controller when hosted (`Virtualization/lkvm`, passed as
`APP_FALLBACK_DIR`); else install lkvm or pass `LKVM` (`--lkvm`). Without
lkvm the suite SKIPs naming `--lkvm`, `LKVM` and `Virtualization/lkvm`.

## Cases

- boot for each vCPU count; the guest console shows the kernel banner
- guest kernel line `smp: Brought up 1 node, N CPUs` equals the requested count
- `lkvm stop --name` ends the guest without TERM or KILL and leaves no lkvm process
- no KVM/vGIC fault in the kernel log window

## Parameters

| Option | Environment / YAML | Default |
|---|---|---|
| `--lkvm` | `LKVM` | the staged `APP_FALLBACK_DIR/lkvm` or `APP_FALLBACK_DIR/bin/lkvm`, then `lkvm` or `kvmtool` from PATH, `/usr/bin/lkvm`, `/usr/local/bin/lkvm` |
| - | `APP_FALLBACK_DIR` | unset; the LAVA controller sets it to the staged `lkvm` folder when `Virtualization/lkvm` is hosted. A pushed payload directory may also carry `Image` and an optional `initramfs.cpio.gz`; its `lkvm` is used before the image's, its `Image` after the image paths |
| `--kernel` | `GUEST_KERNEL` | `/usr/share/qcom-kvm/Image`, `/boot/Image`, host `/boot/vmlinuz*` |
| `--initrd` | `GUEST_INITRAMFS` | none |
| `--cmdline` | `GUEST_CMDLINE` | `console=ttyS0 loglevel=8 panic=0` |
| `--cpus` | `GUEST_VCPUS` | `1` |
| `--mem-mb` | `GUEST_MEM_MB` | `128` |
| `--boot-timeout` | `BOOT_TIMEOUT` | `120` |
| `--stop-timeout` | `STOP_TIMEOUT` | `20` |
| `--cpu-list` | `CPU_LIST` | `1` and `min(2, nproc)` |

## Image matrix

| Image | Ships lkvm | Expected |
|---|---|---|
| Yocto base | no kvmtool in packagegroup-qcom-virtualization; `lkvm` staged by the LAVA controller when hosted | PASS on boards with `/dev/kvm`, the staged `lkvm` and a guest `Image`; SKIP when one of them is missing |
| Yocto overlay | as base | as base |
| debian, ubuntu, centos | not validated: native runs paused | - |

## Standalone usage

Copy the suite and `Runner/utils` to the target and run as root:

```sh
cd Runner/suites/Virtualization/KVM/KVM_Kvmtool_Guest_Validation
./run.sh --kernel /path/to/Image [--initrd /path/to/initramfs.cpio.gz]
cat KVM_Kvmtool_Guest_Validation.res
```

The same script, defaults and verdict are used under LAVA. The guest console
of every run is printed to the log and kept in `results/KVM_Kvmtool_Guest_Validation/<run>/`.
A guest is considered booted when the console shows the kernel reaching
init (or the root filesystem mount), so a kernel without an initramfs is
enough. The guest is ended with `lkvm stop --name <guest>`; a guest that
needs SIGTERM or SIGKILL is a FAIL.

## Result

- PASS: every case passed and no KVM fault was logged.
- FAIL: a case failed, an option is invalid, or `/dev/kvm` exists but is unusable.
- SKIP: `/dev/kvm` is absent, or `lkvm` or a guest kernel is in neither the
  image nor `APP_FALLBACK_DIR`; the lkvm reason names `--lkvm`, `LKVM` and the
  hosted `Virtualization/lkvm`, and every reason lists the paths searched.

The KVM fault scan prints its window, lines read, patterns, each counted line
with the rule it matched (`[KVM-FAULT-ERROR]`, `[KVM-FAULT-BLOCK]`) and a
collected/benign/counted summary; a FAIL names the first counted line.
