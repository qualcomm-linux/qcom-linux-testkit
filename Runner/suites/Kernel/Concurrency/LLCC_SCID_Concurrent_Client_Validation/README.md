# LLCC_SCID_Concurrent_Client_Validation

Starts N readers that re-check every LLCC node together with M memory-copy clients (dd, traffic through the system cache) and asserts the provider state (bound driver, register-layout digest, bank count) never differs from the baseline, EDAC shows no new uncorrectable error and the kernel log is clean. This proves provider state stability under concurrent memory traffic. It does not activate or deactivate slices (in-kernel API only, open gap: concurrent llcc_slice_activate/deactivate refcounting needs a consumer use case or a test module). Readers and loaders are sized from nproc when not given (auto).

Build requirement: Yocto base and overlay images (CONFIG_QCOM_LLCC from the
kernel; no overlay-only package is needed). The suites read only the device
tree, sysfs, /proc/iomem, debugfs `devices_deferred` and the kernel log; the
LLCC slice API (`llcc_slice_getd`, `llcc_slice_activate`,
`llcc_slice_deactivate`) is in-kernel only (drivers/soc/qcom/llcc-qcom.c) and
has no userspace ABI, so slice activation is observed through its effects.

## Standalone usage

```sh
cd Runner/suites/Kernel/Concurrency
./run.sh [--workers N|auto] [--loaders N|auto] [--duration S] [--load-mb MB]
cat LLCC_SCID_Concurrent_Client_Validation.res
```

Options match the YAML params WORKERS, LOADERS, DURATION, LOAD_MB.

## SKIP conditions

- No enabled `qcom,*-llcc` node in the runtime device tree (platform without LLCC).

A bound-driver or layout defect, or an LLCC error in the kernel log, is a FAIL.
The verdict and the deciding values are printed to the console.
