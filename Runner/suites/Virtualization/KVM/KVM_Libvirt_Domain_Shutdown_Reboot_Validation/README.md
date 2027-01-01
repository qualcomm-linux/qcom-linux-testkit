# KVM_Libvirt_Domain_Shutdown_Reboot_Validation

## Overview

Guest-requested `virsh shutdown` and `virsh reboot`. Level: functional. PRD PR63162. Build requirement: base image with libvirt (`virsh`,
`libvirtd` or `virtqemud`), `/dev/kvm` and a guest kernel; the domain uses
direct kernel boot (no network). It reuses the helpers of `Runner/utils/lib_libvirt.sh`
(guest discovery, domain XML, cleanup) and `Runner/utils/lib_libvirt_state.sh`.

## Cases

- the domain is defined with `on_poweroff` and `on_reboot` set to destroy, so a guest power-off or reboot ends in shut off
- `virsh shutdown` / `virsh reboot`: when the guest reacts within `GUEST_REACT_SEC` the domain must end shut off and the qemu pid must exit; the domain must start again afterwards
- the built-in stub guest must react: a shutdown or reboot that libvirt rejects, or that the stub ignores, FAILs; a stub that cannot be written FAILs the gate
- when a guest kernel from the image or `--kernel` ignores the request or libvirt rejects it (no ACPI, PSCI or power-button handler in that guest) the case is logged as `not-applicable` (a SKIP record), the domain is destroyed and the destroy and restart are still asserted; the suite result is then SKIP (FAIL when any case failed), never PASS, because the guest-driven shutdown or reboot did not run
- a request that leaves the domain in a state other than running or shut off FAILs
- `shutdown --mode agent` without a guest-agent channel is rejected and the domain stays running
- `shutdown` of a shut off domain is rejected
- no KVM/vGIC/EL2 fault lines in the kernel log added during the run

## Parameters

| Option | Environment | Default |
|---|---|---|
| `--uri` | `LV_URI` | `qemu:///system` |
| `--kernel` | `GUEST_KERNEL` | the built-in stub Image unless `--kernel` or `--rootfs` is given (then image search paths, host /boot, the stub) |
| `--rootfs` | `GUEST_ROOTFS` | image search paths, optional |
| `--cmdline` | `GUEST_CMDLINE` | `console=ttyAMA0 earlycon panic=-1` |
| `--mem-mb` | `GUEST_MEM_MB` | `128` |
| `--vcpus` | `GUEST_VCPUS` | `1` |
| `--running-timeout` | `RUNNING_TIMEOUT` | `30` |
| `--hold-sec` | `HOLD_SEC` | `2` |
| `--guest-react-sec` | `GUEST_REACT_SEC` | `20` |

Whether the guest reacts depends on the guest kernel and userspace. Without
`--kernel` or `--rootfs` the suite uses the built-in stub Image (`lv_make_stub_kernel`):
a kernel found on the image or host without a rootfs would panic at root mount and
end shut off by itself, which cannot be told from a reaction. The stub reacts: on a
direct kernel boot (no firmware-loaded ACPI) the QEMU `virt` machine wires its power
button to PL061 GPIO line 3 at 0x09030000 (QEMU `hw/arm/virt.c`, `create_gpio_devices`)
and pulses it on `system_powerdown`, which libvirt sends for `virsh shutdown` and, with
`on_reboot` destroy, for `virsh reboot`. The line is raised for only 100 ms of guest
time (QEMU `hw/gpio/gpio_key.c`), and with the guest MMU and caches off the stub's
delay between two reads can be longer, so the stub does not sample its level: it polls
the PL061 raw interrupt status (GPIORIS), which latches the edge until it is cleared
(QEMU `hw/gpio/pl061.c`), then calls PSCI SYSTEM_OFF. Both requests therefore end in
shut off, and a stub that does not react is a FAIL. A kernel given with `--kernel`
(or found with `--rootfs`) without a power-button handler yields the not-applicable
path and a SKIP result.

Image applicability: libvirt, libvirtd, virsh and qemu come from
`packagegroup-qcom-virtualization` (meta-qcom-distro), which `qcom-console-image.bb`
installs when `DISTRO_FEATURES` contains `virtualization` (set in
`conf/distro/include/qcom-base.inc`), so the base and overlay images ship them. An
image without `virsh`, without a reachable libvirt daemon or without `/dev/kvm`
(for example a board that boots under Gunyah instead of the EL2 KVM configuration)
SKIPs with that reason. A present but unusable `/dev/kvm` or a daemon that refuses
`virsh` FAILs.

## Standalone usage

Copy the suite and `Runner/utils` to the target and run as root:

```sh
cd Runner/suites/Virtualization/KVM/KVM_Libvirt_Domain_Shutdown_Reboot_Validation
./run.sh --kernel /path/to/Image
cat KVM_Libvirt_Domain_Shutdown_Reboot_Validation.res
```

The same script, defaults and verdict are used under LAVA. Evidence is kept in
`results/KVM_Libvirt_Domain_Shutdown_Reboot_Validation/<run>/` and the console log prints every step, return code and
sampled value. Domains are named `tklv-<pid>-<tag>` and are destroyed and
undefined on exit, including on HUP, INT and TERM.

## Result

- PASS: every recorded case passed (SKIP records for cases that cannot be proven are listed).
- FAIL: a wrong state, the built-in stub guest not reacting to, or libvirt rejecting, shutdown or reboot, the built-in stub not writable, a failed destroy or restart, an agent-mode or shut-off shutdown that is not rejected, a kernel fault line, or an invalid option.
- SKIP: `virsh` missing, libvirt daemon unreachable, `/dev/kvm` absent, no guest kernel usable with `--kernel` or `--rootfs`, or a guest kernel other than the built-in stub did not react to (or libvirt rejected) a shutdown or reboot request.
