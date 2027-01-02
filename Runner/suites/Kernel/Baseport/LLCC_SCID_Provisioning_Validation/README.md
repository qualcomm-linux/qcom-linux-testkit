# LLCC_SCID_Provisioning_Validation

Validates the inputs the qcom-llcc driver needs to provision the slice (SCID) table: reg-names llcc<N>_base banks numbered from 0, llcc_broadcast_base (required with more than one bank) and llcc_broadcast_and_base, reg and reg-names entry counts, interrupt names, the qcom-llcc binding of each node, each region claimed in /proc/iomem and no LLCC error in dmesg.

Build requirement: Yocto base and overlay images (CONFIG_QCOM_LLCC from the
kernel; no overlay-only package is needed). The suites read only the device
tree, sysfs, /proc/iomem, debugfs `devices_deferred` and the kernel log; the
LLCC slice API (`llcc_slice_getd`, `llcc_slice_activate`,
`llcc_slice_deactivate`) is in-kernel only (drivers/soc/qcom/llcc-qcom.c) and
has no userspace ABI, so slice activation is observed through its effects.

## Standalone usage

```sh
cd Runner/suites/Kernel/Baseport
./run.sh [--strict-iomem 0|1]
cat LLCC_SCID_Provisioning_Validation.res
```

Option: `--strict-iomem` (YAML `STRICT_IOMEM`, default 1).

## SKIP conditions

- No enabled `qcom,*-llcc` node in the runtime device tree (platform without LLCC).
- /proc/iomem hides addresses or the reg cannot be translated: only that claim check is not counted.

A bound-driver or layout defect, or an LLCC error in the kernel log, is a FAIL.
The verdict and the deciding values are printed to the console.
