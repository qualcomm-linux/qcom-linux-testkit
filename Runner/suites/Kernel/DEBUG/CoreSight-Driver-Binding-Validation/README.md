# CoreSight-Driver-Binding-Validation

Validation of CoreSight driver binding: every enabled arm,coresight-*/qcom,coresight-*/tpdm/tpda/tnoc/tgu/ctcu devicetree node must have a platform or AMBA device, a bound driver and a coresight-bus device with the same fwnode, and the kernel log must show no CoreSight probe failure.

Level: functional.

Build requirement: debug build only (distro=debug, `DEBUG_BUILD` kernel: base fragments + `debug.config` + `qcom_debug.config`). CoreSight debug features are validated on the debug image only.

A board whose devicetree has no enabled CoreSight node SKIPs (hardware absent). `CONFIG_CORESIGHT` unset while CoreSight nodes are enabled is a FAIL.

Model: the coresight-bus device is a child of the physical platform/AMBA device and shares its fwnode (`coresight_register()` in drivers/hwtracing/coresight/coresight-core.c), so `<csdev>/../of_node` must resolve to the devicetree node. The helper library is `Runner/utils/lib_coresight_binding.sh`.

## Standalone usage

```
cd Runner/suites/Kernel/DEBUG/CoreSight-Driver-Binding-Validation
./run.sh [options]
cat CoreSight-Driver-Binding-Validation.res
```

No LAVA, network or controller is needed. Evidence is written to `results/CoreSight-Driver-Binding-Validation/`.

## Parameters

- `--exclude-csdev EXCLUDE_CSDEV` (YAML `EXCLUDE_CSDEV`, default `^arm,coresight-cpu-debug$`)
- `--load-modules LOAD_MODULES` (YAML `LOAD_MODULES`, default `1`)
- `--required REQUIRED` (YAML `REQUIRED`, default `0`)

Cases: inventory, device exists, driver bound, coresight-bus device with matching fwnode, disabled node has no csdev, deferred-probe list, kernel log probe failures, orphan/duplicate devices (logged).

SKIP: no enabled CoreSight node, no devicetree, or kernel log unreadable (that sub-check only). With `--required 1` the first two FAIL. Enabled nodes with CONFIG_CORESIGHT=n or a missing coresight bus FAIL: on the debug build that is an unbound-node defect.

Module autoload: a driver built as a module is loaded by udev only through the modalias of its device, so the module must export a device table (`MODULE_DEVICE_TABLE`). With `--load-modules 1` (default) the test modprobes the modalias of every unbound device (the sysfs `modalias` attribute, or the `MODALIAS=` line of `uevent` for AMBA devices), re-checks and unloads what it loaded. A node that stays unbound FAILs. For each one the console shows its modalias, the modules `modprobe -R` resolves that alias to (marked loaded when present; a module other than the node's driver only shares a wildcard alias, for example etm4x matches every JEDEC CoreSight peripheral ID), and for AMBA devices the peripheral ID (`00000000` means the ID registers were never read, so no driver can match).

Kernel log: the probe-failure scan reads the ring buffer with `dmesg` first and falls back to the journal. A log with fewer than 10 lines counts as unreadable, so that sub-check is a SKIP.
