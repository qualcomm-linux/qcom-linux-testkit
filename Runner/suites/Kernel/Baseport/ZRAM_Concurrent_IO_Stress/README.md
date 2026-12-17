# ZRAM_Concurrent_IO_Stress

Stresses zram with concurrent I/O. The suite creates `--devices` test-owned
zram devices, assigns the offered compression algorithms in turn so several
run at once, and splits each device into `--workers` regions. Each worker
writes its own tagged dataset (compressible, zero-filled and random pages) to
its region and verifies it, `--iterations` times, all workers in parallel.

PASS requires:

- every worker read back its own data on every iteration, so lost, stale or
  misplaced writes between regions or devices are detected
- the block layer counted the verification reads on each device, so the data
  came from zram, using direct I/O when `dd` supports it and a device cache
  flush otherwise
- no zram failed reads or writes, and no zram, BUG, Oops or hung task
  messages in the kernel log during the stress
- with `--suspend-cycles`, every suspend to RAM succeeded while the I/O ran,
  confirmed through `/sys/power/suspend_stats`

Existing zram devices are not used. All workers and devices are stopped and
removed on exit, including on failure, timeout or interruption.

## Usage

```sh
./run.sh
./run.sh --devices 8 --workers 4 --iterations 100 --size-mb 32
./run.sh --suspend-cycles 5 --suspend-seconds 10
```

| Option | Default | Meaning |
|---|---|---|
| `--devices` | `4` | Test-owned zram devices, 1 to 16 |
| `--workers` | `2` | Concurrent workers per device, 1 to 16 |
| `--iterations` | `10` | Minimum write and verify passes per worker. With `--suspend-cycles`, workers keep running until the last resume |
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
- `MemAvailable` of at least twice the total device size

## Results

`ZRAM_Concurrent_IO_Stress.res` holds the overall result. Worker status
files, datasets, zram statistics, the suspend log and kernel messages are
under `./results/ZRAM_Concurrent_IO_Stress/run-*`.
