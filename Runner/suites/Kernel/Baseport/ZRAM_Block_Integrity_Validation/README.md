# ZRAM_Block_Integrity_Validation

Validates zram compressed RAM block storage on a test-owned device. For each
compression algorithm, the suite writes a mixed dataset (compressible text,
zero-filled pages and random pages), reads it back from the device and checks:

- the read-back digest matches the written data, and the block layer counted
  the reads, so the data came from zram rather than the page cache
- `mm_stat` `orig_data_size` equals the written pages, `same_pages` covers the
  zero-filled pages, and `compr_data_size` is smaller than the stored pages
- `io_stat` reports no failed reads or writes
- the device resets and is removed again, and the kernel logged no zram faults

The suite creates its own device through `/sys/class/zram-control/hot_add`
and never reconfigures an existing zram device such as a system swap device.
A modular zram driver is loaded when needed and unloaded afterwards.

## Usage

```sh
./run.sh
./run.sh --algorithms lz4,zstd --size-mb 64
./run.sh --required 1
```

| Option | Default | Meaning |
|---|---|---|
| `--algorithms` | `auto` | `auto` validates every algorithm the device offers, or give a comma-separated list |
| `--size-mb` | `16` | Dataset size per algorithm, 1 to 1024 MiB |
| `--required` | `0` | `1` reports FAIL instead of SKIP when zram is unavailable |

The Yocto YAML exposes the same options as `ALGORITHMS`, `SIZE_MB` and
`REQUIRED`.

## Prerequisites

- Root, and a kernel with `CONFIG_ZRAM` (built in or as a module)
- Image-provided `dd`, `awk`, `head` and a digest tool (`sha256sum`, `md5sum`
  or `cksum`). No packages are installed at runtime.
- `MemAvailable` of at least three times `--size-mb`, and the dataset size of
  free space in the current directory

## Results

`ZRAM_Block_Integrity_Validation.res` holds the overall result. Evidence,
including the dataset, `dd` logs and kernel messages logged during the test,
is under `./results/ZRAM_Block_Integrity_Validation/run-*`.

- PASS: every selected algorithm stored and returned the data intact with
  consistent accounting
- FAIL: a selected algorithm was rejected, data or accounting was wrong, the
  kernel logged zram faults, or the test-owned device could not be removed.
  Kernel faults are zram or zsmalloc errors, swap-device errors, BUG/WARNING
  splats whose header or stack is in zram, zsmalloc, the swap code or bio
  submission, and crash, oops, hung task or lockup reports of any task.
  Other WARNING splats, for example from a Wi-Fi driver, a shrinker run by
  kswapd or a blk-mq storage driver, are logged as warnings only.
- SKIP: zram is not available in this kernel and `--required` is `0`, or
  `MemAvailable` is below three times `--size-mb`
