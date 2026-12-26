Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# CMA Heap Allocation KPI

Measures how long `DMA_HEAP_IOCTL_ALLOC` takes on the CMA DMA-BUF heap, in
two phases:

1. **idle**: no other load;
2. **pressure**: verifying anonymous memory clients
   (`Runner/utils/memory_pressure_client.py`) hold `--pressure-pct` percent
   of MemAvailable. Movable pages the page allocator placed in the CMA area
   must then be migrated out before each allocation, which is the latency a
   camera or display client sees on a loaded system.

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
