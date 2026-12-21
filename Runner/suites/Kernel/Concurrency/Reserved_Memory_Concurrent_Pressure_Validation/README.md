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
  quarter of the CMA area that is free when the load starts (`CmaFree`), so
  a failure is not a capacity limit. By default their number is detected on
  the DUT: half of the online CPUs, at most 8, reduced so that their buffers
  fit that quarter; the log prints the value it used;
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

The log reports the pages migrated and the CMA memory in use at full
pressure. The PASS line says whether CMA migration was exercised: movable
pages enter the CMA area only while its free pages exceed half of the zone's
free pages or regular pages run out (`__rmqueue` in `mm/page_alloc.c`), so
at the default pressure on boards with enough memory nothing is migrated
and the allocators exercise the CMA allocation path alone. A non-zero
`pgmigrate_success` is reported as "possibly exercised" because the counter
is system-wide and also counts compaction. It also
reports `pgmigrate_fail`, `compact_stall` and `allocstall` before the load and
their growth after it, which show whether a client was blocked in reclaim or
compaction.

The memory clients compare 256 pages at a time and log each verify pass's
duration. On release a client abandons a periodic pass in progress and runs one
final pass over every page. The stop deadline is the larger of 90 s and three
times the slowest measured fill or pass plus 30 s, at most 600 s, so a slow CPU
is not reported as a failed client. A client still running at the deadline
FAILs, and the log gives its state, CPU time and last CPU.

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
