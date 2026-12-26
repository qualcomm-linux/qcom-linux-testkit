Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# CMA Heap Lifecycle Validation

Functional validation of the contiguous memory allocator (CMA) areas through
every DMA-BUF heap that exports one (`/dev/dma_heap/default_cma_region`, the
area name such as `reserved`, and the heaps of reusable `shared-dma-pool`
nodes). It complements `DMA_BUF_Heap_Validation`, which checks one
allocate, map and sync transaction per heap.

Checks:

1. The CMA areas the kernel reported at boot (`cma: Reserved ... at` and
   `created CMA memory pool at`) add up to `CmaTotal`, lie inside System RAM
   in `/proc/iomem` and overlap no `no-map` carveout.
2. Per heap, `DMA_HEAP_IOCTL_ALLOC` with a zero length, a nonzero fd field,
   an fd flag outside `O_CLOEXEC | O_ACCMODE`, a heap flag, and an unknown
   ioctl number fails with `EINVAL`, and `cma_alloc_success` and
   `cma_alloc_fail` in `/proc/vmstat` do not move.
3. A request larger than `CmaTotal` fails with `ENOMEM` and counts one CMA
   allocation failure.
4. `--cycles` times: buffers of `--buffer-kb` are allocated until `ENOMEM`.
   Each must read back zero, gets its own pattern, and all are verified after
   the last allocation, so overlapping buffers are detected. The count must
   stay within `CmaTotal`, `cma_alloc_success` must grow by at least that
   count, and every later cycle must fit as many buffers as the first one
   (one less is tolerated), so pages a release does not return are detected.
5. No kernel fault and no CMA or DMA-BUF error besides the expected
   `alloc failed` reports of the deliberate `ENOMEM` cases. Only faults
   traced to the memory, CMA, DMA-BUF, allocator or reclaim code count;
   other kernel faults, such as a display WARNING, are logged as a warning
   (`kernel-other-faults.log`).

While an area is exhausted, other drivers allocating from it at that moment
get `ENOMEM`. Each cycle holds the buffers only while they are verified.

## Prerequisites

- Root, `CONFIG_CMA`, `CONFIG_DMABUF_HEAPS_CMA` and Python 3.
- No CMA area or no CMA heap gives SKIP.

## Usage

```sh
./run.sh
./run.sh --buffer-kb 2048 --cycles 5
./run.sh --heap default_cma_region
```

Evidence, including per-cycle buffer counts and the kernel log of the run,
is saved under `results/CMA_Heap_Lifecycle_Validation/`.
