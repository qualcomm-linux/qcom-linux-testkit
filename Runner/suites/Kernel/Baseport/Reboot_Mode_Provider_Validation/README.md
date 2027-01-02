Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# Reboot_Mode_Provider_Validation

Validates the reboot-mode providers, which pass a `reboot <mode>` request
(such as `reboot bootloader`) to the boot firmware, without rebooting the
target.

The test reads the runtime device tree for enabled reboot-mode provider nodes
that declare `mode-<name>` properties: a `*reboot-mode` compatible (such as
`nvmem-reboot-mode` or `syscon-reboot-mode`), a PMIC PON (`qcom,*-pon`) or a
node named `reboot-mode`. It reports SKIP when there is none. For each node it
requires:

- a device created for the node;
- a driver bound to the device. An unbound device is FAIL with the reason:
  for the PSCI `reboot-mode` node, an auxiliary device of the PSCI driver
  (`arm-psci.psci-reboot-mode.N`), the `CONFIG_PSCI_REBOOT_MODE` state;
  otherwise a deferred probe, a logged probe failure or a missing driver;
- when the kernel has `/sys/class/reboot-mode`, the driver's
  `reboot_modes` to list every mode the node declares
  (`drivers/power/reset/reboot-mode.c`).

Whether the boot firmware acts on a mode cannot be checked from Linux: a
bootloader or EDL request leaves the target outside Linux, so this suite does
not issue one. `Warm_Reboot_Cycle_Validation` tests a normal reboot.

## Usage

```sh
./run.sh
```

Evidence is written to `./results/Reboot_Mode_Provider_Validation/run-*` and
the result to `./Reboot_Mode_Provider_Validation.res`.

## Image applicability

Traced at meta-qcom 57fe715f and meta-qcom-distro 6e214da. Every image runs
the linux-qcom 6.18 kernel (`recipes-kernel/linux/linux-qcom_6.18.bb`, SRCREV
76cf458b). It is configured from `defconfig`, `kernel/configs/hardening.config`,
`arch/arm64/configs/prune.config` and `arch/arm64/configs/qcom.config`. Two
builds add fragments:

- debug (`ci/debug.yml`, `DEBUG_BUILD = "1"`): `kernel/configs/debug.config`
  and `arch/arm64/configs/qcom_debug.config`;
- RT (`linux-qcom-rt_6.18.bb`): `arch/arm64/configs/rt.config`.

The base image is `qcom-multimedia-image`. The overlay image is
`qcom-multimedia-proprietary-image`, which does `require
qcom-multimedia-image.bb`, so userspace is the same on both. The distro sets
`INIT_MANAGER = "systemd"` in `conf/distro/include/qcom-base.inc`.

| Image | Verdict | Packaging |
|---|---|---|
| base | runs | `CONFIG_SYSCON_REBOOT_MODE=y`, `CONFIG_NVMEM_REBOOT_MODE=m`, `CONFIG_POWER_RESET_QCOM_PON=m` (`defconfig`); the kernel at 76cf458b has no `CONFIG_PSCI_REBOOT_MODE` symbol |
| overlay | runs | as base |
| debug | runs | as base |
| RT | runs | as base |

Which providers exist comes from the board devicetree. A board with no provider
node gives SKIP.
