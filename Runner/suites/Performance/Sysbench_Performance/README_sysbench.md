# Sysbench_Performance

This suite runs a **repeatable Sysbench performance baseline** on Yocto/QLI targets in a CI-friendly way.

It runs the following test cases for one or more thread counts and for N iterations:

- **CPU** (`sysbench cpu`)  
- **Memory bandwidth** (`sysbench memory`)  
- **Threads** (`sysbench threads`)  
- **Mutex** (`sysbench mutex`)  
- **File I/O throughput** (`sysbench fileio`) — **seqwr / seqrd / rndwr / rndrd**

For each case it:
- prints sysbench output live to console (and saves per-iteration logs),
- records per-iteration KPIs into `*.values` files,
- prints a compact per-iteration KPI line (`ITER_SUMMARY`) to console,
- computes averages and writes `OUT_DIR/sysbench_summary.txt`,
- optionally appends per-iteration + avg rows to a CSV (only if `CSV_FILE` is provided),
- optionally enforces PASS/FAIL **baseline gating** (when a baseline file is provided or auto-detected).

---

## KPIs collected (and “better” direction)

| Case | KPI name (run.sh / baseline key) | Unit | Better |
|---|---|---:|---|
| CPU | `cpu_time_sec` | seconds | **lower** |
| Memory | `memory_mem_mbps` | MB/s | **higher** |
| Threads | `threads_time_sec` | seconds | **lower** |
| Mutex | `mutex_time_sec` | seconds | **lower** |
| File I/O seq write | `fileio_seqwr_mbps` | MB/s | **higher** |
| File I/O seq read | `fileio_seqrd_mbps` | MB/s | **higher** |
| File I/O rnd write | `fileio_rndwr_mbps` | MB/s | **higher** |
| File I/O rnd read | `fileio_rndrd_mbps` | MB/s | **higher** |

> Note: even if you think of reads as “GB/s”, the suite **stores and gates in MB/s** for consistency.  
> If you have a baseline in GB/s, convert to MB/s (GB/s × 1024).

---

## Baseline gating (PASS/FAIL)

Baseline gating is enabled when either:
- `BASELINE_FILE` / `--baseline FILE` is set, **or**
- `./sysbench_baseline.conf` exists in the **same folder as `run.sh`** (auto-detected).

`ALLOWED_DEVIATION` / `--delta` controls tolerance:

- **Higher-is-better** metrics (MB/s):  
  **PASS** if `avg >= baseline * (1 - delta)`  
  (recommend **0.05** → “>= 95% of baseline”)
- **Lower-is-better** metrics (seconds):  
  **PASS** if `avg <= baseline * (1 + delta)`  
  (recommend **0.05** → “<= 105% of baseline”)

The console shows a per-metric GATE line and `sysbench_summary.txt` includes a `gate_*` section.

---

## Baseline file format (`sysbench_baseline.conf`)

Plain `key=value` format (comments allowed with `#`). Keys are per-thread-count:

```
# ---- Threads = 4 ----
cpu_time_sec.t4=3.483
memory_mem_mbps.t4=4120.000
threads_time_sec.t4=3.703
mutex_time_sec.t4=0.004

fileio_seqwr_mbps.t4=0.400
fileio_seqrd_mbps.t4=29.300
fileio_rndwr_mbps.t4=0.610
fileio_rndrd_mbps.t4=29.300
```

Use `t1`, `t4`, `t8`, … matching your `THREADS_LIST`.

---

## Parameters (env vars / CLI)

The suite is controlled by environment variables (and equivalent CLI flags). Typical params:

### Common
- `OUT_DIR` (default `./sysbench_out`) – where logs / values / summary go
- `ITERATIONS` (default `1`)
- `TIME` (default `30`)
- `RAND_SEED` (default `1234`)
- `THREADS_LIST` (default `"4"`) – space-separated list of thread counts
- `TASKSET_CPU_LIST` (default empty) – passed to `taskset -c`, e.g. `"6-7"`
- `BASELINE_FILE` (default empty; auto-detects `sysbench_baseline.conf` next to `run.sh`)
- `ALLOWED_DEVIATION` (default `0.10`; recommended `0.05`)
- `CSV_FILE` (default empty → **no CSV by default**)

### CPU
- `CPU_MAX_PRIME` (default `20000`)

### Threads
- `THREAD_LOCKS` (default `20`)
- `THREAD_YIELDS` (default empty → sysbench default)

### Memory
- `MEMORY_OPER` (default `write`) – `read|write`
- `MEMORY_ACCESS_MODE` (default `rnd`) – `seq|rnd`
- `MEMORY_BLOCK_SIZE` (default `1M`)
- `MEMORY_TOTAL_SIZE` (default `100G`)

### File I/O
File I/O uses sysbench `fileio` with a **prepare → run → cleanup** flow.
sysbench creates its `test_file.N` files in its current directory, so the
suite runs every fileio step (prepare, the KPI runs and cleanup) from
`FILEIO_DIR`, and removes the datasets afterwards, also when it is stopped
with INT or TERM. Earlier versions ran the KPI dataset in the directory the
suite was started from and left it there, so fileio KPIs measured that
filesystem instead.

When `FILEIO_DIR` is not set or empty (the YAML default is `""`), the suite
picks it: `/var/tmp/sysbench_fileio` (or `/tmp/sysbench_fileio` when
`/var/tmp` is not writable) when that is on storage with room for the
datasets, else `sysbench_fileio` under the working directory (the suite
directory under LAVA) when that is, and logs the choice. On Yocto images
`/var/tmp` links to the tmpfs `/var/volatile/tmp`, so there the dataset goes
under the working directory, on the root file system: the storage the
fileio KPIs measured when the KPI runs used the working directory. When
neither is on storage with room, the usual directory is used. A
`FILEIO_DIR` that is set (with the variable or `--fileio-dir`) is used as
given. On tmpfs or ramfs the suite warns that the fileio KPIs measure RAM,
and on overlay, squashfs or a type it cannot read that they may not
measure storage; these are the types it does not pick. The log prints the
file system type and free space of `FILEIO_DIR`. Before prepare, the suite
SKIPs with the sizes in the message when the KPI dataset
(`--fileio-total-size`) plus the validation dataset
(`--fileio-validate-size`) plus 32 MiB do not fit.

Recommended knobs (names match the suite params):
- `FILEIO_DIR` – directory where files are created (empty: picked as above; a tmpfs path such as `/tmp` measures RAM)
- `FILE_TOTAL_SIZE` – total size per file, e.g. `1G`
- `FILE_BLOCK_SIZE` – e.g. `4K`, `1M`
- `FILE_NUM` – number of files, e.g. `1`, `4`
- `FILE_IO_MODE` – e.g. `sync` (stable), `async`
- `FILE_FSYNC_FREQ` – optional, e.g. `0` (disable) or `1` (every op)

> Your `run.sh` may expose additional `FILE_*` knobs; keep them documented here as you add them.

### Tool failure and FileIO data validation
Every sysbench run (prepare, CPU, memory, threads, mutex and each fileio mode)
is checked after it ends. A nonzero exit status or any `FATAL:` line in its log
makes the suite FAIL, with the run label, the reason and the log path in the
console. A run that aborted no longer only lowers an average.

After the KPI runs, one separate fileio pass checks data integrity, with
`--validate=on` on every step, so every block carries a checksum and its
offset and sysbench checks each block it reads back (`Checksum mismatch` or
`Offset mismatch` stops it):

1. remove files an earlier run left and prepare a small dataset; prepare
   must report `N bytes written in`, because it reuses full-size files
   without writing them;
2. drop the page cache and read every block once (`seqrd`);
3. `rndrw` for `--fileio-validate-time` seconds;
4. drop the page cache and read every block again, so the blocks rewritten
   by `rndrw` are checked too.

The cache drops need root; without it the reads may come from the page cache,
and the log says so. Each step FAILs if sysbench fails, if
`Validation checks: on` is missing from the log, or if no block was read
back. The KPI runs keep running without validation, so their throughput
numbers are unchanged.

- `--fileio-validate 0|1` (default `1`) - run the validation pass
- `--fileio-validate-time SEC` (default `10`) - duration of the rndrw run
- `--fileio-validate-size SIZE` (default `64M`) - dataset size, in 4 files under `FILEIO_DIR/validate`

---

## Safety warning for File I/O

`sysbench fileio` **creates files and performs reads/writes** in `FILEIO_DIR`.

To avoid accidental wear / regression noise:
- With `FILEIO_DIR` empty, the dataset can land on the root file system (the working directory); point `--fileio-dir` at a **dedicated mount** to keep it off `/`, and keep sizes small.
- `FILEIO_DIR=/tmp/...` (tmpfs) gives low-noise numbers for CI gating, but they measure RAM, not storage.

---

## Outputs

In `OUT_DIR/` you will see:

- `*_iterN.log` — full sysbench stdout/stderr per test case + iteration
- `*.values` — one KPI value per iteration (for averaging)
- `sysbench_summary.txt` — averages + gating summary
- Optional CSV (only when `CSV_FILE` is set)

Result file:
- `./Sysbench_Performance.res` — `PASS` / `FAIL` / `SKIP`

---

## Examples (using our `run.sh`)

All examples are run from:

```
cd Runner/suites/Performance/Sysbench_Performance/
```

### 1) Full suite (CPU + memory + threads + mutex + fileio)
```
./run.sh
```

### 2) 3 iterations, pin to big cores, tighter gating (95% baseline)
(Uses `./sysbench_baseline.conf` automatically if present.)
```
./run.sh --iterations 3 --threads-list "4" --taskset-cpu-list "6-7" --delta 0.05
```

### 3) Explicit baseline file path
```
./run.sh --baseline ./sysbench_baseline.conf --delta 0.05
```

### 4) Enable CSV (NOT default)
```
./run.sh --csv ./sysbench_out/sysbench.csv
```

### 5) CPU time focus (reduce noise)
You can’t “run only CPU” without editing the script, but you can reduce runtime:
```
./run.sh --iterations 1 --time 15 --cpu-max-prime 20000 --threads-list "4"
```
Then read:
- console `ITER_SUMMARY ... cpu_time_sec=...`
- `OUT_DIR/cpu_t4.values`
- CSV rows (if enabled)

### 6) Memory bandwidth focus (use seq vs rnd)
```
MEMORY_ACCESS_MODE=seq ./run.sh --iterations 1 --threads-list "4"
MEMORY_ACCESS_MODE=rnd ./run.sh --iterations 1 --threads-list "4"
```

### 7) File I/O on tmpfs (measures RAM, low noise)
```
FILEIO_DIR=/tmp/sysbench_fileio ./run.sh --iterations 1 --threads-list "4"
```

### 8) File I/O heavier workload (be careful)
```
FILEIO_DIR=/tmp/sysbench_fileio FILE_TOTAL_SIZE=1G FILE_BLOCK_SIZE=4K FILE_NUM=4 ./run.sh --iterations 1 --threads-list "4"
```

### 9) Verifying seq/rnd IO KPIs
After the run, check:
- `sysbench_summary.txt` for:
  - `fileio_seqwr_mbps`, `fileio_seqrd_mbps`, `fileio_rndwr_mbps`, `fileio_rndrd_mbps`
- per-iteration logs:
  - `fileio_*_iter*.log`

---

## LAVA YAML integration

Your LAVA test definition should:
- `cd Runner/suites/Performance/Sysbench_Performance/`
- run `./run.sh`
- publish `Sysbench_Performance.res` via `send-to-lava.sh`

Keep `CSV_FILE` empty by default (to avoid extra artifacts) and enable only when you explicitly need CSV.

---

## Image applicability

Traced at meta-qcom 57fe715f and meta-qcom-distro 6e214da. Every image runs
the linux-qcom 6.18 kernel (`recipes-kernel/linux/linux-qcom_6.18.bb`, SRCREV
76cf458b). It is configured from `defconfig`, `kernel/configs/hardening.config`,
`arch/arm64/configs/prune.config` and `arch/arm64/configs/qcom.config`. Two
builds add fragments:

- debug (`ci/debug.yml`, `DEBUG_BUILD = "1"`): `kernel/configs/debug.config`
  and `arch/arm64/configs/qcom_debug.config`;
- RT (`linux-qcom-rt_6.18.bb`): `arch/arm64/configs/rt.config`.

The base image is `qcom-multimedia-image`. The overlay image is
`qcom-multimedia-proprietary-image`, which does `require
qcom-multimedia-image.bb`, so userspace is the same on both. The distro sets
`INIT_MANAGER = "systemd"` in `conf/distro/include/qcom-base.inc`.

| Image | Verdict | Packaging |
|---|---|---|
| base | runs | `sysbench` from `packagegroup-qcom-utilities-profile-utils` and `packagegroup-qcom-benchmark`; `taskset` from `util-linux` |
| overlay | runs | as base |
| debug | runs | as base |
| RT | runs | as base |

On Debian, Ubuntu and CentOS the images do not ship `sysbench`. When the
command is missing, `check_dependencies` installs the `sysbench` package
through the shared package provider (Debian and Ubuntu archives; EPEL 10 on
CentOS, which the image enables with `epel-release`). This needs a network
uplink. Without one, the suite SKIPs with `missing dependencies sysbench`.

## License

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.  
SPDX-License-Identifier: BSD-3-Clause
