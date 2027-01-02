Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# CMA_Validation

Validates that the Contiguous Memory Allocator (CMA) is enabled, that the
reservation the kernel made matches what was configured, and that the CMA
runtime interfaces are healthy. When a CMA-backed dma-buf heap is available it
also allocates and releases a small buffer from CMA.

## Checks

| Area | What the script does |
|---|---|
| Kernel config | `check_kernel_config` for `CONFIG_CMA` and `CONFIG_DMA_CMA`. Optional values (`CONFIG_CMA_DEBUG`, `CONFIG_CMA_SIZE_MBYTES`, `CONFIG_CMA_SIZE_SEL_MBYTES`, `CONFIG_CMA_AREAS`, `CONFIG_DMABUF_HEAPS_CMA`) are only logged, through `kernel_config_state`. All lookups go through the shared helpers. |
| Memory statistics | Reads `CmaTotal` and `CmaFree` from `/proc/meminfo` and logs total, free and used. |
| Command line | Finds the last `cma=` token in `/proc/cmdline` (`64M`, `512K`, `1G`, plain bytes, an `@placement` suffix is ignored) and logs `cma_pernuma=` / `numa_cma=` if present. |
| Device tree | `check_dt_nodes` on `<dt-root>/reserved-memory` first, then every enabled child node is read. Nodes with `compatible = "shared-dma-pool"` or a `linux,cma-default` property are logged with `reusable`, `no-map`, `linux,cma-default`, `size` and `alignment`. A node counts as a CMA pool when it is `reusable` and not `no-map`. A `linux,cma-default` node that is not reusable, or is no-map, is a FAIL because the kernel rejects it. Size and alignment are read from one or two 32-bit cells. A pool described only by `reg` is logged but its size is not parsed. |
| Size comparison | Builds an expected minimum for `CmaTotal`: the `cma=` size if present, otherwise the sum of the device-tree pool sizes, otherwise `CONFIG_CMA_SIZE_MBYTES` when `CONFIG_CMA_SIZE_SEL_MBYTES=y`. `CmaTotal` must be at least that value minus a tolerance of 5 percent (minimum 4096 kB), because the kernel rounds reservations to its CMA alignment. `CmaTotal` larger than expected is not an error: other pools and per-NUMA areas add to it, and the script says so in the log. `cma=0` with `CmaTotal` of 0 is reported as SKIP. With no `cma=` and no device-tree pool, the script warns that any CMA area comes from the kernel built-in default. |
| Kernel log | `scan_dmesg_errors` with a CMA-specific module regex, output under `CMA_Validation_logs/kernel`. The captured snapshot is then searched (no extra `dmesg` call) for reservation messages (`cma: Reserved`, `created CMA memory pool`, `reserved mem: initialized node linux,cma`, `CMA:.*reserved`) and for allocation failures (`cma_alloc: ... alloc failed`, `Failed to allocate contiguous memory`, `dma_alloc_from_contiguous ... fail`, `cma: ... allocation failed`). |
| debugfs | `CONFIG_CMA_DEBUGFS` is not required: the per-area statistics are optional. If debugfs is not mounted, the script mounts it at `/sys/kernel/debug` when run as root and unmounts it again at the end. When the CMA directory cannot be reached the script prints the reason and remediation as a WARN and records a SKIP, it does not FAIL. For every area it logs `count`, `used` and `maxchunk` and any other readable file except `alloc`, `free` and `bitmap`, and checks that `count` is non-zero and that `used` and `maxchunk` do not exceed it. A mismatch between the sum of the area counts and `CmaTotal` is logged as a warning. |
| vmstat | Logs every `nr_free_cma` / `cma_*` line of `/proc/vmstat` and reports `cma_alloc_success` and `cma_alloc_fail`. PASS when both are present. A non-zero `cma_alloc_fail` is a warning only. SKIP when the counters are absent. |
| Active allocation | See below. |

## Active allocation check

The script looks for a CMA-backed heap in `/dev/dma_heap` (`default_cma_region`,
`reserved`, `linux,cma` or `default-pool`) and runs the repository
`Runner/utils/dmabuf_heap_runner.py` against it with a 1 MiB buffer and a
30 second timeout. The runner allocates, maps, checks and releases the buffer,
and unmaps and closes everything it opened. `CmaFree`, `cma_alloc_success` and
`cma_alloc_fail` are sampled before and after.

- PASS when the runner reports PASS. FAIL when the allocation from the CMA heap
  fails.
- A further PASS is recorded when `cma_alloc_success` advanced. If it did not,
  or `cma_alloc_fail` advanced, or `CmaFree` did not recover after the release,
  the script only logs a warning, because another CMA user (camera, video,
  display) may be active at the same time.
- SKIP, with the reason in the log, when `CMA_ACTIVE_CHECK=0`, `CmaTotal` is 0,
  no CMA heap exists (`CONFIG_DMABUF_HEAPS_CMA` is missing), the heap node is
  not openable by the current user, Python 3 or the runner is missing, or
  `CmaFree` is below 4 MiB.

No multimedia or camera workload is started.

## Prerequisites

- A kernel with `CONFIG_CMA` and `CONFIG_DMA_CMA`. `CONFIG_CMA_DEBUGFS` is
  optional: without it the per-area statistics are skipped.
- Root is recommended: debugfs, `/dev/dma_heap` and `dmesg` are usually
  restricted to root.
- Base utilities: `grep`, `awk`, `sed`, `cat`, `tr`, `od`, `wc`, `id`. When one
  is missing the test is a SKIP, packages are never installed. `getconf` is
  optional, and the active check additionally needs an image-provided Python 3.

## Usage

```sh
cd Runner
./run-test.sh CMA_Validation
```

or directly:

```sh
cd Runner/suites/Kernel/Baseport/CMA_Validation
./run.sh
CMA_ACTIVE_CHECK=0 ./run.sh
```

| Variable | Default | Meaning |
|---|---|---|
| `CMA_ACTIVE_CHECK` | `auto` | `auto` runs the active allocation check when possible, `0` disables it. Any other value is a FAIL. |

The LAVA definition declares the same variable as a parameter.

## Results and logs

Files are written to the directory the test is started from, normally the
suite directory:

| File | Content |
|---|---|
| `CMA_Validation.res` | `CMA_Validation PASS`, `FAIL` or `SKIP` |
| `CMA_Validation_logs/kernel/` | `dmesg_snapshot.log`, `dmesg_errors.log` and access diagnostics from `scan_dmesg_errors` |
| `CMA_Validation_logs/cma_init_messages.log` | CMA reservation lines found in the kernel log |
| `CMA_Validation_logs/cma_alloc_failures.log` | CMA allocation failure lines found in the kernel log |
| `CMA_Validation_logs/dt_reserved_memory_nodes.list` | Enabled reserved-memory nodes |
| `CMA_Validation_logs/vmstat_cma.log` | CMA lines of `/proc/vmstat` |
| `CMA_Validation_logs/cma_active_alloc.{log,tsv}` | Output and report of the active allocation |

These files are runtime output and must not be committed. `run.sh` always exits
with status 0, the verdict is in the `.res` file. If `init_env` cannot be found
the script writes `CMA_Validation FAIL` to `./CMA_Validation.res` first.

## PASS, FAIL and SKIP

- FAIL: `CONFIG_CMA` or `CONFIG_DMA_CMA` is not enabled;
  `CmaTotal`/`CmaFree` are missing or inconsistent; `CmaTotal` is 0 (without
  `cma=0`); `CmaTotal` is below the expected size by more than the tolerance;
  an unparsable `cma=` value; an unusable `linux,cma-default` node; no
  reservation message in the log while `CmaTotal` is 0; CMA errors or
  allocation failures in the kernel log; no CMA area in debugfs or inconsistent
  area statistics; the active allocation fails; an invalid `CMA_ACTIVE_CHECK`.
  If `CONFIG_CMA` itself is not enabled the test stops there.
- SKIP (for the individual check): unreadable kernel configuration, no device
  tree or no `reserved-memory` node, kernel log unavailable, debugfs unreachable
  (reason in the log), vmstat counters absent, or any condition listed for the
  active allocation. A required base utility missing skips the whole test.
- PASS: no check failed and at least one check passed.

## Limits

- Device-tree sizes are lower bounds only. A pool described by `reg` instead of
  `size`, per-NUMA areas and alignment correctness against the kernel pageblock
  size are not evaluated.
- The active allocation exercises the dma-buf CMA heap only. It does not drive
  camera, video or display allocations.
