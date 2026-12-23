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
