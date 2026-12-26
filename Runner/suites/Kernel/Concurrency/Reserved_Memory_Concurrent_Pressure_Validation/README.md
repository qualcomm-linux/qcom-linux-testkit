Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# Reserved Memory Concurrent Pressure Validation

Concurrency validation of the device-tree reserved-memory map and the CMA
areas. Three kinds of clients start together and share the memory the map
protects:

- `--workers` anonymous memory clients (`memory_pressure_client.py`) fill
  `--pressure-pct` percent of MemAvailable (at most `--max-mb` MiB), each page
  with its own pattern, and re-verify every page every 5 s while held;
- `--cma-clients` allocators (`dmabuf_heap_cycle.py`) cycle zeroed, pattern
  verified buffers on the CMA DMA-BUF heap. Together they use at most a
  quarter of `CmaTotal`, so a failure means the kernel did not migrate the
  movable pages that borrowed the CMA area;
- `--readers` loops read `/proc/iomem` and compare its System RAM and
  reserved lines with the baseline.

While the load is held, `--samples` checks re-verify against the baseline the
placement of every reserved region (no overlap, no-map regions outside System
RAM, mapped regions reserved inside it), the System RAM and reserved ranges,
`CmaTotal` and, on debug builds, the debugfs CMA areas.

PASS needs all of these, and a FAIL names the first violation:

- the map is unchanged in every sample and after release;
- every memory client read back its pages and no client was killed;
- every CMA allocator completed cycles without a failure, and
  `cma_alloc_fail` did not grow;
- every reader saw the same map;
- MemAvailable recovers within `--recover-pct` percent;
- the kernel log has no OOM kill, page allocation failure, CMA failure or
  fault in the memory, CMA, DMA-BUF, allocator or reclaim code. Other
  kernel faults, such as a display WARNING, are logged as a warning
  (`kernel-other-faults.log`).

The log reports the pages migrated and the CMA memory in use or borrowed at
full pressure, so it shows whether CMA migration was exercised.

## Prerequisites

Root, Python 3, a runtime device tree with `/reserved-memory`, and readable
`/proc/iomem` addresses. Without a CMA area or CMA heap the CMA part is
skipped and the rest still runs.

## Usage

```sh
./run.sh
./run.sh --workers 4 --pressure-pct 70 --cma-clients 4 --hold-seconds 120 --samples 10
```

Evidence is saved under `results/Reserved_Memory_Concurrent_Pressure_Validation/`.
