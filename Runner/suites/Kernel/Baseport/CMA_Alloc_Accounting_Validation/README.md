# CMA_Alloc_Accounting_Validation

Debug build validation of CMA allocation accounting through
`/sys/kernel/debug/cma/<area>/alloc` and `free` (CONFIG_CMA_DEBUGFS,
`mm/cma_debug.c`, `mm/cma.c`).

Per area:
- An area whose reserved-memory pool is listed in `memory-region` by a DT
  node with `qcom,vmids` is a FAIL and is never allocated: that driver hands
  the pool to other VMs (`qcom_scm_assign_mem`) while the page allocator
  still owns it, so a Linux access resets the SoC. The fix is a `no-map` pool.
- Size sweep (1 page, one `order_per_bit` granule, 7 pages, `--pages`): `used`
  grows by N (or N rounded up to the granule on kernels that report the bitmap
  weight), `/proc/vmstat cma_alloc_success` and sysfs `alloc_pages_success`
  grow, `free` restores `used` to the baseline and `release_pages_success`
  grows. An alloc that fails while `maxchunk` has room is a FAIL.
- Negative: non-numeric write rejected; alloc of `count + 1` pages fails and
  leaves `used` unchanged; `free` with nothing held changes nothing.
- Partial free of a block: split when `order_per_bit` is 0, kept otherwise.
- Over-free releases only the owned block.
- `maxchunk` never exceeds `count - used`.
- No new BUG/WARNING in the kernel log (the expected "alloc failed" CMA
  message of the oversize case is not scanned).

## Standalone usage

```
./run.sh [--pages N] [--area NAME]
```
Run as root on a debug build. Env `PAGES` is the default of `--pages`.
Results go to `CMA_Alloc_Accounting_Validation.res` and `results/`.

## SKIP reasons
No `<area>/alloc` file (no CONFIG_CMA_DEBUGFS or debugfs unmounted), not root,
area busy (used changes between reads) or too small for any tested size.

Build requirement: debug build.
