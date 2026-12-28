# CMA_Alloc_Stability

Debug build validation: repeated debugfs alloc/free cycles over every CMA area
with rotating sizes (1, granule, 7, 64, 256 pages). Each iteration asserts the
accounting of `CMA_Alloc_Accounting_Validation`; the first failing iteration is
reported. At the end `used` must equal its baseline, the open file descriptor
count must not grow and the kernel log must show no new BUG/WARNING.

## Standalone usage

```
./run.sh [--iterations N] [--duration SEC] [--time-budget SEC]
```
Run as root on a debug build. Env `ITERATIONS` (50) and `DURATION` (0, when
set it replaces the iteration count per area). `--time-budget` (600 s, 0 for
no limit) stops starting cycles that could end past that run time, so the
verdict is published inside the CI timeout; stopping early is a FAIL that
names the cycles run and the longest cycle.

An area whose reserved-memory pool a DT consumer hands to other VMs
(`qcom,vmids` on the `memory-region` user) is a FAIL and is never allocated,
because a Linux access to it resets the SoC.

## SKIP reasons
No CMA debugfs alloc interface, not root, or every area busy or too small.
Iterations whose size does not fit are counted as not testable and shown.

Build requirement: debug build.

Resource health: MemAvailable and SUnreclaim are sampled before and after and printed; FAIL when SUnreclaim grows by more than `SLAB_GROWTH_KB` (8192, `--slab-growth-kb`; a configurable bound, not derived from board data) or, when /sys/kernel/debug/kmemleak is present, the cma-related report count grows after a scan.
