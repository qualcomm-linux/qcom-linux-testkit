# DeviceTree_HW_Capability_KPI

Measure the cost of reading the runtime device-tree root identity (compatible, model, msm-id, board-id) in microseconds per snapshot (OPS per sample) and of hashing /sys/firmware/fdt with SHA-256 in microseconds per hash (HASH_OPS per sample), median/min/max over SAMPLES samples after a warm-up. Every read is compared with the baseline bytes and hash. Base build, default workload. Optional goals MAX_IDENTITY_US and MAX_FDT_HASH_MS.

Config: base image. The runtime device tree and `/sys/firmware/fdt` are present
on every image; a missing runtime device tree is a SKIP, an unreadable root
compatible is a FAIL.

## Standalone usage

```sh
./run.sh [--samples N] [--ops N] [--hash-ops N] [--max-identity-us US] [--max-fdt-hash-ms MS]
```

Parameters map one to one to the YAML params of the same name. Results are
written to `DeviceTree_HW_Capability_KPI.res` and the table to
`results/DeviceTree_HW_Capability_KPI.csv`; evidence is under
`results/DeviceTree_HW_Capability_KPI`. The median is the shared
`numeric_min_median_max` value (the mean of the two middle samples for an
even `--samples`).

## SKIP conditions

- runtime device tree is not exposed;
- required base utilities are unavailable.

When `/sys/firmware/fdt` is unreadable (it is root-only and absent when the
kernel's CRC check of the FDT fails) or `sha256sum` is missing, the hash is not
measured and the PASS line says so; with `--max-fdt-hash-ms` set that is a
FAIL naming the cause.

## Timing resolution

The clock is `/proc/uptime` (10 ms resolution). Each sample therefore runs the
identity read OPS times and the fdt SHA-256 HASH_OPS times and reports
microseconds per operation. Each operation runs `od` or `sha256sum` as a child
process, so the numbers include process spawn, not only the kernel read.
`MAX_FDT_HASH_MS` is still given in milliseconds per hash and is compared
with the median converted to microseconds.
