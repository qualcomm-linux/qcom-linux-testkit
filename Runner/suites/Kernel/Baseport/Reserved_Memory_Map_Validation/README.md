Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# Reserved_Memory_Map_Validation

Validates the device-tree reserved-memory map (PR40227, Memory map). It
compares the enabled `/reserved-memory` child nodes of the runtime device tree
with the regions the kernel reserved at boot (`drivers/of/of_reserved_mem.c`)
and with `/proc/iomem`.

The suite requires:

- `/reserved-memory` to use the root `#address-cells` and `#size-cells` and to
  have a `ranges` property. Otherwise the kernel ignores every region.
- no reserved-memory error in the boot log, for example a failed reservation,
  a failed dynamic allocation, a node whose driver rejected it, or
  `OVERLAP DETECTED`;
- every static region (`reg`) to have an `OF: reserved mem:` boot record with
  the device-tree address, size and `no-map`/`reusable` type;
- every dynamic region (`size`) to be allocated with that size, aligned to its
  `alignment`, and placed inside one of its `alloc-ranges` entries;
- every `shared-dma-pool` and `restricted-dma-pool` region to be initialized by
  its reserved-memory driver. When debugfs is mounted, a reusable (CMA) pool's
  `/sys/kernel/debug/cma/<name>` area must match the reserved region;
- no two reserved regions to overlap;
- every `no-map` region to stay out of `System RAM` in `/proc/iomem`;
- every mapped region to lie inside `System RAM` and be fully covered by nested
  `reserved` entries, so the page allocator cannot hand it out.

The kernel reserves only the first `reg` entry of a node. Further entries are
checked the same way, so an extra entry that Linux maps is reported.

The suite runs as root, because `/proc/iomem` shows zero addresses to other
users. It SKIPs without root, without a `/reserved-memory` node, or when
`/proc/iomem` addresses are hidden. When the kernel log no longer reaches
early boot (neither `dmesg` nor the journal), the boot-record checks and the
dynamic regions are recorded as SKIP, and the `/proc/iomem` placement of the
static regions still decides the result.

Yocto images use the image-provided tools, and no packages are installed on
any distribution.

## Usage

```sh
cd Runner/suites/Kernel/Baseport/Reserved_Memory_Map_Validation
./run.sh
cat Reserved_Memory_Map_Validation.res
```

The suite takes no options. Evidence, including the saved `/proc/iomem`, the
boot log and the parsed region tables, is kept under
`results/Reserved_Memory_Map_Validation/` in the current directory.
