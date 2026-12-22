# ZRAM_Concurrent_IO_Stress

Stresses zram with concurrent I/O. The suite creates `--devices` test-owned
zram devices, assigns the offered compression algorithms in turn so several
run at once, and splits each device into `--workers` regions. Each worker
writes its own tagged dataset (compressible, zero-filled and random pages) to
its region and verifies it, all workers in parallel. Every worker alternates
two datasets of its own (A and B), so each pass overwrites the region with
different data. Workers run at least `--iterations` passes and keep going
until `--duration` seconds have passed.

PASS requires:

- every worker read back the dataset of the pass it just wrote, so lost,
  stale or misplaced writes between passes, regions or devices are detected.
  A read-back of the previous pass's dataset is reported as a lost rewrite
- the block layer counted, on each device, at least the read and the write
  sectors of every reported pass, so the data went to and came from zram,
  using direct I/O when `dd` supports it and a device cache flush otherwise
- no zram failed reads or writes, no zram or swap-device messages, no
  WARNING/BUG splat in zram, zsmalloc, the swap code or bio submission, and
  no crash, oops, hung task or lockup report of any task in the kernel log
  during the stress. Other WARNING splats, for example from a Wi-Fi driver,
  a shrinker run by kswapd or a blk-mq storage driver, are logged as
  warnings only
- with `--suspend-cycles`, every suspend to RAM succeeded while the I/O ran,
  confirmed through `/sys/power/suspend_stats`

Existing zram devices are not used. All workers and devices are stopped and
removed on exit, including on failure, timeout or interruption.

## Usage

```sh
./run.sh
./run.sh --devices 8 --workers 4 --iterations 100 --size-mb 32
./run.sh --duration 0 --iterations 10
./run.sh --suspend-cycles 5 --suspend-seconds 10
```

| Option | Default | Meaning |
|---|---|---|
| `--devices` | `4` | Test-owned zram devices, 1 to 16 |
| `--workers` | `2` | Concurrent workers per device, 1 to 16 |
| `--iterations` | `10` | Minimum write and verify passes per worker. With `--suspend-cycles`, workers keep running until the last resume |
| `--duration` | `180` | Minimum stress time in seconds, `0` stops after `--iterations`. An explicit value must be shorter than `--timeout`. Without `--duration`, a `--timeout` of 180 or less lowers the default to `--timeout` minus 60 (at least 0) |
| `--size-mb` | `16` | Size of each device in MiB |
| `--suspend-cycles` | `0` | Suspend to RAM cycles during the I/O, `0` disables suspend |
| `--suspend-seconds` | `5` | RTC wake delay of each suspend |
| `--timeout` | `1800` | Deadline for all workers in seconds |
| `--required` | `0` | `1` reports FAIL instead of SKIP when zram is unavailable |

The Yocto YAML exposes each option as a named parameter. Suspend cycles are
off by default because they need a working RTC wake source.

## Prerequisites

- Root and `CONFIG_ZRAM`
- Image-provided `dd`, `awk`, `head`, `kill` and a digest tool; `rtcwake` and
  suspend to RAM when `--suspend-cycles` is used. No packages are installed.
- `MemAvailable` of at least twice the total device size, and twice the total
  device size of free space in the current directory for the datasets. The
  suite SKIPs with the measured values otherwise

## Results

`ZRAM_Concurrent_IO_Stress.res` holds the overall result. Worker status
files, datasets, zram statistics, the suspend log and kernel messages are
under `./results/ZRAM_Concurrent_IO_Stress/run-*`.
