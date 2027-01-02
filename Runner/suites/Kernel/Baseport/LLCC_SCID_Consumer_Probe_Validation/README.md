# LLCC_SCID_Consumer_Probe_Validation

Checks that the LLCC provider is bound, that no device sits in `devices_deferred` waiting on it (a client calling llcc_slice_getd before the provider probed) and that no client logged a failed slice request.

Build requirement: Yocto base and overlay images (CONFIG_QCOM_LLCC from the
kernel; no overlay-only package is needed). The suites read only the device
tree, sysfs, /proc/iomem, debugfs `devices_deferred` and the kernel log; the
LLCC slice API (`llcc_slice_getd`, `llcc_slice_activate`,
`llcc_slice_deactivate`) is in-kernel only (drivers/soc/qcom/llcc-qcom.c) and
has no userspace ABI, so slice activation is observed through its effects.

## Standalone usage

```sh
cd Runner/suites/Kernel/Baseport
./run.sh
cat LLCC_SCID_Consumer_Probe_Validation.res
```

No options.

## SKIP conditions

- No enabled `qcom,*-llcc` node in the runtime device tree (platform without LLCC).
- debugfs `devices_deferred` is unreadable: that check is recorded as SKIP.

A bound-driver or layout defect, or an LLCC error in the kernel log, is a FAIL.
The verdict and the deciding values are printed to the console.
