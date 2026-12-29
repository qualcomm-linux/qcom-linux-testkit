# ZRAM_Swap_Reclaim_Validation

Validates zram as a swap device under real memory reclaim. The suite:

1. creates a test-owned zram device, formats it with `mkswap` and enables it
   with the highest swap priority, so reclaim uses it before any system swap
2. creates a cgroup v2 child with `memory.max` set to `--limit-mb`, and from
   that cgroup writes `--work-mb` of mixed compressible and random data into a
   test-owned tmpfs
3. requires the write to finish without an OOM kill, at least half of the
   data above the limit to be stored in zram, and the stored data to be
   compressed
4. reads the file back from the cgroup, forcing swap-in, and compares its
   digest with the written data
5. deletes the file, turns swap off and requires zram to hold no more than
   the swap header written by mkswap, which shows freed swap slots reach the
   zram driver

zswap is disabled for the test cgroup when `memory.zswap.max` exists, so
reclaimed pages go to zram rather than the zswap pool.

Existing swap devices and zram devices are not modified. The tmpfs, cgroup
and zram device are removed on exit, including on failure or interruption.

## Usage

```sh
./run.sh
./run.sh --work-mb 256 --limit-mb 32 --algorithm zstd
./run.sh --required 1
```

| Option | Default | Meaning |
|---|---|---|
| `--algorithm` | `default` | Compression algorithm, `default` keeps the kernel default |
| `--work-mb` | `64` | tmpfs data written from the cgroup, 8 to 1024 MiB |
| `--limit-mb` | `16` | cgroup `memory.max`, at least 4 MiB and at most half of `--work-mb` |
| `--required` | `0` | `1` reports FAIL instead of SKIP when a prerequisite is unavailable |

The Yocto YAML exposes these as `ALGORITHM`, `WORK_MB`, `LIMIT_MB` and
`REQUIRED`.

## Prerequisites

- Root, `CONFIG_ZRAM`, `CONFIG_SWAP` and `CONFIG_MEMCG`
- cgroup v2 mounted at `/sys/fs/cgroup` with the memory controller enabled
  for child cgroups
- Image-provided `mkswap`, `swapon`, `swapoff`, `mount`, `dd` and a digest
  tool. No packages are installed at runtime.
- `MemAvailable` of at least three times `--work-mb`

## Results

`ZRAM_Swap_Reclaim_Validation.res` holds the overall result. Evidence,
including `/proc/swaps`, cgroup `memory.events` and `memory.stat`, zram statistics and kernel
messages logged during the test, is under
`./results/ZRAM_Swap_Reclaim_Validation/run-*`.

- PASS: reclaim swapped the data to zram, it read back intact and freeing it
  released the zram storage
- FAIL: the write was OOM killed, too little data reached zram, data changed,
  zram kept data after swapoff, the kernel logged faults or cleanup failed.
  Kernel faults are zram or zsmalloc errors, swap-device read or write errors
  and bad swap entries (`mm/page_io.c`, `mm/swapfile.c`), BUG/WARNING splats
  whose header or stack is in zram, zsmalloc, the swap code or bio
  submission, and crash, oops, hung task or lockup reports of any task.
  Other WARNING splats, for example from a Wi-Fi driver, a shrinker run by
  kswapd or a blk-mq storage driver, are logged as warnings only.
- SKIP: zram, swap tools, cgroup v2 memory control or enough free memory is
  unavailable and `--required` is `0`
