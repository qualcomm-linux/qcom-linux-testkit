Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# Peripheral_Memory_Map_Validation

Validates the peripheral memory map (PR40227, Memory map). Every
`/proc/iomem` region claimed by a platform or AMBA driver (AMBA covers the
CoreSight components) must lie inside the device-tree `reg` of the device
that claimed it.

The suite finds the claiming device from the region name. Drivers that use
`devm_ioremap_resource()` name a region `<device> [<resource>]`, and AMBA
devices register their region under the device name. It then:

- translates the device node's `reg` to CPU physical addresses through the
  `ranges` of every parent bus, like the kernel's default bus translator;
- uses the `reg-names` entry when the region carries that name, or the `reg` of
  the named node when a driver mapped a region of another node;
- otherwise uses the entry of that name in an enabled child node, because some
  drivers map their child nodes' registers under the parent device. The
  multi-bus SPMI PMIC arbiter does this: it claims each bus's `cnfg`,
  `chnl_owner` and `intr` registers as `c400000.arbiter <name>`;
- requires the claimed region to lie inside that `reg` entry;
- requires reading `/proc/iomem` not to fault the kernel: a fault whose call
  trace is in the `/proc/iomem` code fails the test, other kernel faults in
  the window are printed as a warning and saved in `kernel-other-faults.log`.

The kernel names a device after its translated first `reg` address. A device
whose name does not match the translation, or whose bus cannot be translated
by the default rules (no `ranges`, PCI or ISA), is not checked. These devices
are listed in `unverified.txt` and logged as a warning, so a translation the
suite cannot reproduce never fails the test.

The suite runs as root, because `/proc/iomem` shows zero addresses to other
users. It SKIPs without root, when the addresses are hidden, or when no
claimed region can be matched to a translatable device node.

Yocto images use the image-provided tools, and no packages are installed on
any distribution.

## Usage

```sh
cd Runner/suites/Kernel/Baseport/Peripheral_Memory_Map_Validation
./run.sh
cat Peripheral_Memory_Map_Validation.res
```

The suite takes no options. Evidence, including the saved `/proc/iomem`, the
translated `reg` of each device, the checked regions and the unverified
devices, is kept under `results/Peripheral_Memory_Map_Validation/` in the
current directory.
