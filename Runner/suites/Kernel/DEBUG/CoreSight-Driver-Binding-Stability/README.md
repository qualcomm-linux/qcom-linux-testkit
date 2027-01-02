# CoreSight-Driver-Binding-Stability

Validation of CoreSight driver binding stability: repeated binding snapshots must keep the baseline state, file descriptors and kernel memory trend stable with no CoreSight kernel error.

Level: stability.

Build requirement: debug build only (distro=debug, `DEBUG_BUILD` kernel: base fragments + `debug.config` + `qcom_debug.config`). CoreSight debug features are validated on the debug image only.

A board whose devicetree has no enabled CoreSight node SKIPs (hardware absent). `CONFIG_CORESIGHT` unset while CoreSight nodes are enabled is a FAIL.

Model: the coresight-bus device is a child of the physical platform/AMBA device and shares its fwnode (`coresight_register()` in drivers/hwtracing/coresight/coresight-core.c), so `<csdev>/../of_node` must resolve to the devicetree node. The helper library is `Runner/utils/lib_coresight_binding.sh`.

## Standalone usage

```
cd Runner/suites/Kernel/DEBUG/CoreSight-Driver-Binding-Stability
./run.sh [options]
cat CoreSight-Driver-Binding-Stability.res
```

No LAVA, network or controller is needed. Evidence is written to `results/CoreSight-Driver-Binding-Stability/`.

## Parameters

- `--iterations ITERATIONS` (YAML `ITERATIONS`, default `30`)
- `--duration DURATION` (YAML `DURATION`, default `0`)
- `--interval INTERVAL` (YAML `INTERVAL`, default `1`)
- `--kernel-growth-kb KERNEL_GROWTH_KB` (YAML `KERNEL_GROWTH_KB`, default `unset`)
- `--exclude-csdev EXCLUDE_CSDEV` (YAML `EXCLUDE_CSDEV`, default `^arm,coresight-cpu-debug$`)

Compares every iteration with the baseline, checks the runner's own descriptors, logs kernel_kb/sunreclaim_kb trend and MemAvailable (log only). The memory trend fails only when `--kernel-growth-kb` is supplied (no limit is invented without data); without it the memory trend is informational and a slow leak does not fail the suite. A baseline with unbound nodes is only warned about: this suite asserts that the state stays unchanged, binding correctness is asserted by CoreSight-Driver-Binding-Validation.

SKIP: no enabled CoreSight node.
