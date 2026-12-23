# CoreSight-Driver-Binding-Validation

Debug build validation of CoreSight driver binding: every enabled arm,coresight-*/qcom,coresight-*/tpdm/tpda/tnoc/tgu/ctcu devicetree node must have a platform or AMBA device, a bound driver and a coresight-bus device with the same fwnode, and the kernel log must show no CoreSight probe failure.

Build requirement: debug build only (distro=debug). Level: functional.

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

Note: tpda/ctcu may be modules that are not autoloaded on debug images; such nodes are modprobed by default (`--load-modules 1`) and re-checked; a node that stays unbound after modprobe FAILs and the modprobe output and module list are printed. `--load-modules 1` modprobes the modalias of unbound devices, re-checks and unloads what it loaded.
