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

Without thresholds the suite only collects the KPIs and passes when every
measurement completed with verified data. Thresholds are opt-in, because
throughput depends on the SoC, CPU frequency policy and system load.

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
| `--min-ratio` | unset | Minimum compression ratio |
| `--min-write-mbps` | unset | Minimum median write MiB/s |
| `--min-read-mbps` | unset | Minimum median read MiB/s |
| `--required` | `0` | `1` reports FAIL instead of SKIP when zram is unavailable |

The Yocto YAML exposes the same options. Threshold parameters default to
`null` and are then omitted.

## Prerequisites

- Root and `CONFIG_ZRAM`
- Image-provided `dd`, `awk`, `sort`, `date` and a digest tool. No packages
  are installed at runtime.
- `MemAvailable` of at least three times `--size-mb`

## Results

`ZRAM_Compression_KPI.res` holds the overall result. `zram_kpi.tsv`, the
dataset and zram statistics are under `./results/ZRAM_Compression_KPI/run-*`.
