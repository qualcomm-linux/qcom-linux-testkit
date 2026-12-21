Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# Reserved Memory Map Stability

Stability validation of the device-tree reserved-memory map and the CMA
areas. Each round starts the concurrent load of
`Reserved_Memory_Concurrent_Pressure_Validation` at a lower level: verifying
anonymous memory clients filling `--pressure-pct` percent of MemAvailable,
`--cma-clients` CMA heap allocators (by default half of the online CPUs, at
most 8, reduced to fit a quarter of the free CMA area, `CmaFree`) and one `/proc/iomem`
reader. It holds
the load for `--hold-seconds`, checks the map while held, releases
everything and checks the map again. Rounds repeat for `--iterations` or
until `--duration` seconds.

A round fails when the map moves, a client dies or reads back changed data,
a CMA allocation fails or a reader sees a different map. The run reports the
first failing round. Across the whole run it also requires:

- `cma_alloc_fail` did not grow;
- file handles, tasks, unreclaimable slab (`SUnreclaim`) and kernel memory
  did not grow beyond the limits used by the other stability suites. Growth
  is measured from the snapshot after the first round that ends past
  `--warmup-seconds` (default 60), because a freshly booted system keeps
  filling kernel caches for minutes. Total and reclaimable slab are reported
  but not judged: they are caches that grow with file activity, while a
  kernel object leak stays in `SUnreclaim` and kernel memory;
- MemAvailable is back within 10 percent of the start;
- on debug builds with kmemleak, no leaked object in CMA, DMA-BUF or memory
  management code;
- no OOM kill, page allocation failure, CMA failure or kernel fault in the
  memory, CMA, DMA-BUF, allocator or reclaim code. Other kernel faults, such
  as a display WARNING, are logged as a warning (`kernel-other-faults.log`).

## Prerequisites

Root, Python 3, a runtime device tree with `/reserved-memory` and readable
`/proc/iomem` addresses. Without a CMA area or CMA heap the rounds run
without the CMA allocators.

## Usage

```sh
./run.sh
./run.sh --iterations 200 --duration 0 --pressure-pct 60 --cma-clients 4
./run.sh --warmup-seconds 0   # judge growth from the first snapshot
```

Per-round results are in `rounds.log` and resource snapshots in
`resources.log` under `results/Reserved_Memory_Map_Stability/`. The snapshots
are also printed to the console as `[resources]` lines. Rounds that pass keep
no further evidence.
