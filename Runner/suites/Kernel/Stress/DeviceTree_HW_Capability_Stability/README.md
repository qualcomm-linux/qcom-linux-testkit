# DeviceTree_HW_Capability_Stability

Repeat the runtime device-tree identity read for ITERATIONS passes (or DURATION seconds) and assert on every pass that compatible, model, msm-id, board-id and the /sys/firmware/fdt sha256 equal the baseline, the shell file descriptor count is unchanged and no new OF/devicetree kernel error appears. Base build.

Config: base image. The runtime device tree and `/sys/firmware/fdt` are present
on every image; a missing runtime device tree is a SKIP, an unreadable root
compatible is a FAIL.

## Standalone usage

```sh
./run.sh [--iterations N] [--duration SECONDS]
```

Parameters map one to one to the YAML params of the same name. Results are
written to `DeviceTree_HW_Capability_Stability.res`; evidence is under `results/DeviceTree_HW_Capability_Stability`.

## SKIP conditions

- runtime device tree is not exposed;
- required base utilities are unavailable.

When `/sys/firmware/fdt` is unreadable or `sha256sum` is missing, the fdt
hash is not compared (WARN) and the PASS line says "fdt sha256 not checked".

## FAIL conditions

- the root identity bytes or the `/sys/firmware/fdt` sha256 differ from the
  baseline in an iteration (both printed);
- the runner shell's open file descriptor count changes;
- an OF/devicetree/fdt kernel error line (`scan_dmesg_errors`), or a fault
  block with a header or stack frame in OF code (an `of_*`, `__of_*`, `fdt_*`
  or `unflatten_*` symbol, `drivers/of/`, an `OF:` line), appears during the
  run that was not in the baseline scan. Lines already present before the
  run are printed and not judged. Reading the device tree logs nothing, so a
  new line comes from any kernel activity in the window (for example a late
  module probe); the FAIL names it.

The `system_resource_snapshot` counters (file handles from
`/proc/sys/fs/file-nr`, slab, `SUnreclaim`, kernel memory) are printed before
and after the run as evidence only. The reads run in short-lived `od` and
`sha256sum` children, so the fd assertion covers the runner shell, not a
kernfs leak.
