# LLCC_SCID_Stability

Repeats the LLCC provider state check for ITERATIONS or DURATION seconds: state must equal the baseline on every iteration; the test's open file descriptors must not grow; EDAC uncorrectable counters and the kernel log must stay clean. MemAvailable is printed but never gates the verdict (no measured baseline exists to set a growth limit). The descriptor check covers the test shell only, and each iteration re-reads DT and sysfs state: it does not cycle slice activate/deactivate (in-kernel API, open gap; needs a consumer use case or a test module).

Build requirement: Yocto base and overlay images (CONFIG_QCOM_LLCC from the
kernel; no overlay-only package is needed). The suites read only the device
tree, sysfs, /proc/iomem, debugfs `devices_deferred` and the kernel log; the
LLCC slice API (`llcc_slice_getd`, `llcc_slice_activate`,
`llcc_slice_deactivate`) is in-kernel only (drivers/soc/qcom/llcc-qcom.c) and
has no userspace ABI, so slice activation is observed through its effects.

## Standalone usage

```sh
cd Runner/suites/Kernel/Stress
./run.sh [--iterations N] [--duration S] [--interval-ms N]
cat LLCC_SCID_Stability.res
```

Options match the YAML params ITERATIONS, DURATION, INTERVAL_MS.

## SKIP conditions

- No enabled `qcom,*-llcc` node in the runtime device tree (platform without LLCC).

A bound-driver or layout defect, or an LLCC error in the kernel log, is a FAIL.
The verdict and the deciding values are printed to the console.
