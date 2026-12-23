# CMA_Area_Validation

Functional check of the Contiguous Memory Allocator.

- `/proc/meminfo`: `CmaTotal` > 0 and `CmaFree` <= `CmaTotal`.
- `/sys/kernel/mm/cma/*/alloc_pages_success|alloc_pages_fail`: numeric counters per area.
- `/sys/kernel/debug/cma/*` (debug build): `count`, `used`, `base_pfn`, `order_per_bit`;
  the sum of area sizes must equal `CmaTotal`, and sysfs and debugfs must list the same areas.
- Kernel log: no CMA related errors.

Usage: `./run.sh [--help]`. No parameters.

SKIP: no `CmaTotal` line in `/proc/meminfo` (kernel without CONFIG_CMA).
FAIL: `CmaTotal` is 0, any value is inconsistent, or the kernel log shows CMA errors.
Sysfs/debugfs checks are skipped silently (INFO) when the interface is absent.
Omitted levels: concurrency, stability and KPI, which need a CMA allocation client
(for example the DMA-BUF heap suite) and are not covered here.

Build requirement: debug build (debug.config merged).
