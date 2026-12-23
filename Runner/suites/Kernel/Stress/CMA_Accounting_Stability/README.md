# CMA_Accounting_Stability

Stability level for CMA accounting. Repeats `ITERATIONS` (default 200, env or `--iterations`)
reads of `/proc/meminfo` CMA fields and the sysfs `alloc_pages_*` counters. Each iteration
asserts CmaTotal is constant, CmaFree <= CmaTotal and counters never decrease; the first
failing iteration is reported. After the loop: file descriptors did not grow, kernel-held
memory and unreclaimable slab show no steady growth, and the kernel log has no CMA errors.

Kernel memory is sampled with `system_resource_snapshot` every `SAMPLE_EVERY` (default 10)
iterations and judged with `system_resource_trend_growth`: it fails only when both the median
and the trimmed mean of the per-sample increments, scaled over the run, exceed
`MAX_KERNEL_TREND_KB` (default 32768) for `kernel_kb` or `MAX_UNRECLAIM_TREND_KB` (default 4096)
for `sunreclaim_kb`. MemAvailable is logged only: it moves with page cache and with services
still starting after boot, which these reads do not touch.

Standalone usage: `./run.sh --iterations 500`, or set the variables above in the environment.
Results go to `CMA_Accounting_Stability.res` and the evidence directory printed at start.

SKIP: no `CmaTotal` in `/proc/meminfo`. FAIL: CmaTotal 0 or any invariant broken.
Note: read-only; it does not allocate CMA memory.

Build requirement: debug build (debug.config merged).
