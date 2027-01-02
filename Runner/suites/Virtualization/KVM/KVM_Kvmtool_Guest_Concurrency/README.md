# KVM_Kvmtool_Guest_Concurrency

## Overview

Concurrent kvmtool guests: N guests with different vCPU counts boot at the same time as separate lkvm processes, keep private consoles, and survive restart churn of one guest while the others run.

Level: concurrency. Build requirement: Yocto base image with `lkvm` (kvmtool) and
`/dev/kvm`. kvmtool is not in `packagegroup-qcom-virtualization` yet, so the
suite SKIPs on images without it unless the job stages `lkvm` and a guest
`Image` in `APP_FALLBACK_DIR`.

## Cases

- N guests start together, each with its own name, vCPU count (1 or 2) and console log
- every guest reaches the kernel boot marker and reports its own vCPU count; one kernel banner per console
- guest 1 is stopped and restarted CHURN times while the others keep running
- every guest ends with lkvm stop and no lkvm process is left

## Parameters

| Option | Environment / YAML | Default |
|---|---|---|
| `--lkvm` | `LKVM` | `lkvm` or `kvmtool` from PATH, `/usr/bin/lkvm`, `/usr/local/bin/lkvm`, then the staged payload |
| - | `APP_FALLBACK_DIR` | unset; a staged kvmtool payload directory: `lkvm` or `bin/lkvm`, `Image` and an optional `initramfs.cpio.gz`, used only after the image |
| `--kernel` | `GUEST_KERNEL` | `/usr/share/qcom-kvm/Image`, `/boot/Image`, host `/boot/vmlinuz*` |
| `--initrd` | `GUEST_INITRAMFS` | none |
| `--cmdline` | `GUEST_CMDLINE` | `console=ttyS0 loglevel=8 panic=0` |
| `--cpus` | `GUEST_VCPUS` | `1` |
| `--mem-mb` | `GUEST_MEM_MB` | `128` |
| `--boot-timeout` | `BOOT_TIMEOUT` | `120` |
| `--stop-timeout` | `STOP_TIMEOUT` | `20` |
| `--guests` | `GUESTS` | `min(4, nproc)`, at least 2 |
| `--churn` | `CHURN` | `2` |

## Image matrix

| Image | Ships lkvm | Expected |
|---|---|---|
| Yocto base | not yet (packagegroup-qcom-virtualization lacks kvmtool) | SKIP until added, then PASS |
| Yocto overlay | not yet | SKIP until added, then PASS |
| debian, ubuntu, centos | not validated: native runs paused | - |

## Standalone usage

Copy the suite and `Runner/utils` to the target and run as root:

```sh
cd Runner/suites/Virtualization/KVM/KVM_Kvmtool_Guest_Concurrency
./run.sh --kernel /path/to/Image [--initrd /path/to/initramfs.cpio.gz]
cat KVM_Kvmtool_Guest_Concurrency.res
```

The same script, defaults and verdict are used under LAVA. The guest console
of every run is printed to the log and kept in `results/KVM_Kvmtool_Guest_Concurrency/<run>/`.
A guest is considered booted when the console shows the kernel reaching
init (or the root filesystem mount), so a kernel without an initramfs is
enough. The guest is ended with `lkvm stop --name <guest>`; a guest that
needs SIGTERM or SIGKILL is a FAIL.

## Result

- PASS: every case passed and no KVM fault was logged.
- FAIL: a case failed, an option is invalid, or `/dev/kvm` exists but is unusable.
- SKIP: `/dev/kvm` is absent, or `lkvm` or a guest kernel is in neither the
  image nor `APP_FALLBACK_DIR`; the reason lists every path searched.

The KVM fault scan prints its window, lines read, patterns, each counted line
with the rule it matched (`[KVM-FAULT-ERROR]`, `[KVM-FAULT-BLOCK]`) and a
collected/benign/counted summary; a FAIL names the first counted line.
