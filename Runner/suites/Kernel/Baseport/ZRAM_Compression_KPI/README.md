# ZRAM_Compression_KPI

Measures zram KPIs for each compression algorithm on a test-owned device,
with a dataset representative of anonymous memory: 60% compressible text,
20% zero-filled and 20% random pages.

For each algorithm the suite runs `--runs` measurements and reports:

| KPI | Meaning |
|---|---|
| `compression_ratio` | Stored, non-same-filled bytes divided by `compr_data_size` |
| `memory_saving_ratio` | `orig_data_size` divided by `mem_used_total`, including allocator overhead |
| `write_mibps_median` | Median MiB/s of writing the dataset with `fsync` |
| `read_mibps_median` | Median MiB/s of reading it back, with direct I/O when `dd` supports it, otherwise after a device cache flush |

The read figure times `dd` to `/dev/null` only. Every run then reads the
data again, untimed, and compares its digest, so KPIs are never reported for
corrupted data and the digest speed does not affect them. Results are logged as `[KPI]` lines and saved as
`zram_kpi.tsv` in the evidence directory.

Every algorithm must also keep its compression ratio between `--min-ratio`
and `--max-ratio`. Both default to `auto` and are derived from the dataset:
- the `auto` floor requires the compressible text pages to shrink at least 2
  times, 1.60 at the default size, so an algorithm that stores pages
  uncompressed fails (lz4 measures 3.08);
- the `auto` ceiling is the highest ratio the dataset allows when its random
  pages are stored as full pages, 4.04 at the default size, so a higher value
  means zram lost or did not account stored data.

The ratio limits used for each algorithm are logged. The run fails when
`io_stat` reports failed reads or writes, or the kernel logged zram, swap or
bio-submission faults, or a crash, oops, hung task or lockup report of any
task, while the suite ran. Other WARNING splats are logged as warnings only.

Throughput floors are opt-in for direct runs, because throughput depends on
the SoC, CPU frequency policy and system load. The Yocto YAML sets
conservative floors, about a fifth of the slowest CI board (RB1: 127 MiB/s
write, 455 MiB/s read), so only a large regression fails.

## Usage

```sh
./run.sh
./run.sh --algorithms lz4,zstd --size-mb 128 --runs 5
./run.sh --min-ratio 2.0 --min-write-mbps 300 --min-read-mbps 500
```

| Option | Default | Meaning |
|---|---|---|
| `--algorithms` | `auto` | `auto` measures every offered algorithm, or give a comma-separated list |
| `--size-mb` | `64` | Dataset size, 8 to 1024 MiB |
| `--runs` | `3` | Measurements per algorithm, the median is reported |
| `--min-ratio` | `auto` | Minimum compression ratio. `auto` derives it from the dataset, `0` disables it |
| `--max-ratio` | `auto` | Maximum compression ratio. `auto` derives it from the dataset |
| `--min-write-mbps` | unset | Minimum median write MiB/s |
| `--min-read-mbps` | unset | Minimum median read MiB/s |
| `--required` | `0` | `1` reports FAIL instead of SKIP when zram is unavailable |

The Yocto YAML exposes the same options. `MIN_RATIO` and `MAX_RATIO` default
to `null`, which omits the option and keeps the `auto` limits. Set
`MIN_RATIO: "0"` to disable the floor. The YAML also passes
`MIN_WRITE_MBPS: "25"` and `MIN_READ_MBPS: "100"`. A `null` throughput floor
is omitted, which disables it.

## Prerequisites

- Root and `CONFIG_ZRAM`
- Image-provided `dd`, `awk`, `sort`, `date` and a digest tool. No packages
  are installed at runtime.
- `MemAvailable` of at least three times `--size-mb`

## Results

`ZRAM_Compression_KPI.res` holds the overall result. `zram_kpi.tsv`, the
dataset, zram statistics and kernel messages logged during the run are under
`./results/ZRAM_Compression_KPI/run-*`.
