# CMA_Alloc_Concurrency

Debug build validation: `--workers` clients write `alloc` of one CMA area at
the same time (all released by one start gate, every PID waited for).

- Phase `fit`: workers x pages fit in one contiguous run; all must succeed and
  `used` must grow by the sum; concurrent `free` must restore the baseline.
- Phase `over`: each client asks for more than half of the free pages, so
  exactly one may succeed; failed allocations must not change `used`.
- `cma_alloc_success` must grow by at least the number of successes.
- No new BUG/WARNING in the kernel log.
- The automatic choice skips an area whose pool a DT consumer hands to other
  VMs (`qcom,vmids`), because allocating from it resets the SoC; naming such
  an area with `--area` is a FAIL.

## Standalone usage

```
./run.sh [--workers N] [--pages N] [--area NAME]
```
Run as root on a debug build. Env `WORKERS` (4, max 16) and `PAGES` (16).

## SKIP reasons
No CMA debugfs alloc interface, not root, no area with workers x pages
contiguous free pages (use smaller `--pages`), or used keeps changing.

Build requirement: debug build.
