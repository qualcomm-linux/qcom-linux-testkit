# KVM_Kvmtool_Guest_Stability

## Overview

Stability of repeated kvmtool guest boot and lkvm stop cycles: every iteration must boot with the right vCPU count and end cleanly, with lkvm fds, leftover processes, MemAvailable, /dev/kvm and the kernel log checked across the run.

Level: stability. Build requirement: Yocto base image with `lkvm` (kvmtool) and
`/dev/kvm`. kvmtool is not in `packagegroup-qcom-virtualization` yet, so the
suite SKIPs on images without it.

## Cases

- each iteration boots, checks the guest vCPU count, ends with lkvm stop
- lkvm fd count within slack of the warm-up iteration
- no leftover lkvm process, `/dev/kvm` still usable
- MemAvailable drop reported, gated only with `--mem-leak-kb`
- the first failing iteration stops the run and its console tail is printed

## Parameters

| Option | Environment / YAML | Default |
|---|---|---|
| `--lkvm` | `LKVM` | `lkvm` from PATH |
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
| Yocto base | not yet (packagegroup-qcom-virtualization lacks kvmtool) | SKIP until added, then PASS |
| Yocto overlay | not yet | SKIP until added, then PASS |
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
- SKIP: `lkvm`, `/dev/kvm` or a guest kernel is absent.
