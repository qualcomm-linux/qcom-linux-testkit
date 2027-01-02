# CoreSight-Driver-Binding-Concurrency

Validation of CoreSight driver binding under concurrency: parallel binding scanners, optionally with a CPU spinner per CPU, must all see the baseline binding state with no CoreSight kernel error.

Level: concurrency.

Build requirement: debug build only (distro=debug, `DEBUG_BUILD` kernel: base fragments + `debug.config` + `qcom_debug.config`). CoreSight debug features are validated on the debug image only.

A board whose devicetree has no enabled CoreSight node SKIPs (hardware absent). `CONFIG_CORESIGHT` unset while CoreSight nodes are enabled is a FAIL.

Model: the coresight-bus device is a child of the physical platform/AMBA device and shares its fwnode (`coresight_register()` in drivers/hwtracing/coresight/coresight-core.c), so `<csdev>/../of_node` must resolve to the devicetree node. The helper library is `Runner/utils/lib_coresight_binding.sh`.

## Standalone usage

```
cd Runner/suites/Kernel/DEBUG/CoreSight-Driver-Binding-Concurrency
./run.sh [options]
cat CoreSight-Driver-Binding-Concurrency.res
```

No LAVA, network or controller is needed. Evidence is written to `results/CoreSight-Driver-Binding-Concurrency/`.

## Parameters

- `--workers WORKERS|auto` (YAML `WORKERS`, default `auto`: one scanner per online CPU from `getconf _NPROCESSORS_ONLN`, an explicit value is capped at 4 x online CPUs)
- `--rounds ROUNDS` (YAML `ROUNDS`, default `10`)
- `--background-load BACKGROUND_LOAD` (YAML `BACKGROUND_LOAD`, default `1`)
- `--exclude-csdev EXCLUDE_CSDEV` (YAML `EXCLUDE_CSDEV`, default `^arm,coresight-cpu-debug$`)

N scanners run `--rounds` snapshots each, all of which must equal a baseline taken twice before the run (a baseline that does not settle in 5 attempts FAILs). Nothing is unbound or written, so any difference is a real state change.

SKIP: no enabled CoreSight node.
