# KVM_Kvmtool_Guest_Stability

## Overview

Stability of repeated kvmtool guest boot and lkvm stop cycles: every iteration must boot with the right vCPU count and end cleanly, with lkvm fds, leftover processes, MemAvailable, /dev/kvm and the kernel log checked across the run.

Level: stability. Build requirement: `/dev/kvm`, `lkvm` (kvmtool) and a guest
kernel `Image` on a Yocto base or overlay image. No image ships kvmtool
(`packagegroup-qcom-virtualization` has no kvmtool): `lkvm` is staged by the
LAVA controller when hosted (`Virtualization/lkvm`, passed as
`APP_FALLBACK_DIR`); else install lkvm or pass `LKVM` (`--lkvm`). Without
lkvm the suite SKIPs naming `--lkvm`, `LKVM` and `Virtualization/lkvm`.

## Cases

- each iteration boots, checks the guest vCPU count, ends with lkvm stop
- lkvm fd count within slack of the warm-up iteration
- no leftover lkvm process, `/dev/kvm` still usable
- MemAvailable drop reported, gated only with `--mem-leak-kb`
- the first failing iteration stops the run and its console tail is printed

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
| `--iterations` | `ITERATIONS` | `5` |
| `--duration` | `DURATION` | `0` |
| `--fd-slack` | `FD_SLACK` | `16` |
| `--mem-leak-kb` | `MEM_LEAK_KB` | `0` |

## Image matrix

| Image | Ships lkvm | Expected |
|---|---|---|
| Yocto base | no kvmtool in packagegroup-qcom-virtualization; `lkvm` staged by the LAVA controller when hosted | PASS on boards with `/dev/kvm`, the staged `lkvm` and a guest `Image`; SKIP when one of them is missing |
| Yocto overlay | as base | as base |
| debian, ubuntu, centos | not validated: native runs paused | - |

## Standalone usage

Copy the suite and `Runner/utils` to the target and run as root:

```sh
cd Runner/suites/Virtualization/KVM/KVM_Kvmtool_Guest_Stability
./run.sh --kernel /path/to/Image [--initrd /path/to/initramfs.cpio.gz]
cat KVM_Kvmtool_Guest_Stability.res
```

The same script, defaults and verdict are used under LAVA. The guest console
of every run is printed to the log and kept in `results/KVM_Kvmtool_Guest_Stability/<run>/`.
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
