# CoreSight-Driver-Binding-KPI

Debug build validation of CoreSight binding inventory time: median, min and max milliseconds of the devicetree walk, device index, coresight-bus index and full snapshot over several samples after warm-up.

Build requirement: debug build only (distro=debug). Level: kpi.

Model: the coresight-bus device is a child of the physical platform/AMBA device and shares its fwnode (`coresight_register()` in drivers/hwtracing/coresight/coresight-core.c), so `<csdev>/../of_node` must resolve to the devicetree node. The helper library is `Runner/utils/lib_coresight_binding.sh`.

## Standalone usage

```
cd Runner/suites/Kernel/DEBUG/CoreSight-Driver-Binding-KPI
./run.sh [options]
cat CoreSight-Driver-Binding-KPI.res
```

No LAVA, network or controller is needed. Evidence is written to `results/CoreSight-Driver-Binding-KPI/`.

## Parameters

- `--samples SAMPLES` (YAML `SAMPLES`, default `15`)
- `--warmup WARMUP` (YAML `WARMUP`, default `2`)
- `--max-snapshot-ms MAX_SNAPSHOT_MS` (YAML `MAX_SNAPSHOT_MS`, default `unset`)
- `--exclude-csdev EXCLUDE_CSDEV` (YAML `EXCLUDE_CSDEV`, default `^arm,coresight-cpu-debug$`)

Writes samples.tsv and kpi.tsv (median/min/max, ms) under results/. Thresholds are optional. FAIL when the binding state changes during measurement (invalid data) or the supplied goal is missed.

SKIP: no enabled CoreSight node.
