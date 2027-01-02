Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# CMA Heap Allocation KPI

Measures how long `DMA_HEAP_IOCTL_ALLOC` takes on the CMA DMA-BUF heap, in
two phases:

1. **idle**: no other load;
2. **pressure**: verifying anonymous memory clients
   (`Runner/utils/memory_pressure_client.py`) hold `--pressure-pct` percent
   of MemAvailable, which is the latency a camera or display client sees
   with most of the memory in use.

The pressure phase measures migration-bound allocation only when movable
pages sit in the CMA area. The page allocator places them there while the
area's free pages exceed half of the zone's free pages, or when regular
pages run out (`__rmqueue` in `mm/page_alloc.c`). With enough memory left
free, the default pressure does not reach that point. The suite prints
`[KPI] cma_heap_alloc_pressure_migration=` from CMA evidence: the CmaFree
before the pressure phase against the idle phase shows whether other pages
held part of the CMA area. `not exercised` when they did not, or when
`pgmigrate_success` did not grow during the phase; `inconclusive` when the
drop is smaller than one buffer; `exercised` when both moved. The label also
prints how much of the CMA area was in use in the idle phase, since after a
long uptime the idle phase can itself be migration-bound. `pgmigrate_success` is system-wide and also counts compaction, so it
only supports the CmaFree evidence. A higher `--pressure-pct` / `--max-mb` measures migration-bound
allocation on boards with enough memory.

Each phase runs `--warmup` unmeasured and `--samples` measured allocations of
`--buffer-kb` (default 4 MiB, lowered to an eighth of CmaTotal) with
`Runner/utils/dmabuf_heap_cycle.py`. Every buffer must read back zero and
keep a written pattern; `cma_alloc_success` must grow by the allocation
count and `cma_alloc_fail` must not grow. The memory clients must keep their
data intact, and the kernel must log no OOM kill, allocation failure or
fault in the memory, CMA, DMA-BUF, allocator or reclaim code. Other kernel
faults, such as a display WARNING, are logged as a warning
(`kernel-other-faults.log`).

Results go to `cma_heap_allocation_kpi.tsv` with the CmaFree and
`pgmigrate_success` delta of each phase, and as `[KPI]` log lines. Without
`--max-idle-median-us` / `--max-pressure-median-us` the latencies are
reported, not judged.

## Prerequisites

Root, Python 3, `CONFIG_CMA`, `CONFIG_DMABUF_HEAPS_CMA` and a CMA area
(CmaTotal above 0).

## Usage

```sh
./run.sh
./run.sh --samples 100 --buffer-kb 1024 --max-pressure-median-us 20000
```
