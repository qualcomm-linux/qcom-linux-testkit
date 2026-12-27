# Tiotest

Tiotest storage KPI runner for Yocto/LE images, aligned to qcom-linux-testkit performance suite conventions.

It runs the requested tiotest modes (sequential + random) for one or more thread counts, for N iterations:
- `seqwr`  Sequential Write
- `seqrd`  Sequential Read
- `rndwr`  Random Write
- `rndrd`  Random Read

Outputs:
- Per-run logs: `OUT_DIR/tiotest_<mode>_t<threads>_iter<it>.log`
- Metrics TSV: `OUT_DIR/tiotest_metrics.tsv`
- Summary: `OUT_DIR/tiotest_summary.txt`
- Result file: `./Tiotest.res` (OVERWRITTEN, not appended; LAVA-friendly)

> Note: The `tiotest -h` shown on RB3GEN2 (v0.3.3) does NOT include `--direct-io`.  
> Some internal forks may have extra flags; this runner follows your target help output and keeps everything non-hardcoded.

---

## Prerequisites

1. `tiotest` binary available on target (in PATH or pass `--tiotest-bin /path/to/tiotest`)
2. A writable directory on the storage you want to benchmark (filesystem mode), OR a block device (raw mode).
3. Recommended: keep system idle and (optionally) use performance governor for more stable KPIs.

Dependencies (checked by script):
- `awk sed grep date tee`
- `tiotest` (or the path you pass)

---

## Quick Start (filesystem mode)

Run on a disk-backed path (recommended, avoids tmpfs variance; `/var/tmp` is tmpfs on Yocto images, where the suite SKIPs on it with `--require-non-tmpfs 1`):

```sh
cd Runner/suites/Performance/Tiotest

./run.sh \
  --out-dir ./tiotest_out \
  --iterations 3 \
  --threads-list "1 4" \
  --tiotest-bin tiotest \
  --use-raw 0 \
  --tiotest-dir /var/tmp/tiotest_fileio \
  --mode-list "seqwr seqrd rndwr rndrd" \
  --seq-block 524288 \
  --seq-file-mb 1024 \
  --rnd-block 4096 \
  --rnd-file-mb 1 \
  --rnd-ops 12500 \
  --hide-latency 1 \
  --drop-caches 0 \
  --set-perf-gov 1 \
  --require-non-tmpfs 1
```

Result:
- `Tiotest.res` contains **one line**: `Tiotest PASS|FAIL|SKIP`
- Summary at `./tiotest_out/tiotest_summary.txt`

### Test directory

When `--tiotest-dir` is not given or empty (the YAML default is `""`), file
system mode picks the directory: `/var/tmp/tiotest_fileio` (or
`/tmp/tiotest_fileio` when `/var/tmp` is not writable) when that is on
storage with room, else `tiotest_fileio` under the working directory (the
suite directory under LAVA) when that is, and logs the choice. The suite
removes that directory at exit, with any data files a failed tiotest run
left in it (tiotest removes them itself when it ends normally). "On
storage" excludes tmpfs, ramfs, overlay, squashfs and types that cannot be
read. On Yocto images
`/var/tmp` links to the tmpfs `/var/volatile/tmp`, so there the runs use the
root file system. Earlier versions did not follow that link: under LAVA the
YAML passed `/var/tmp/tiotest_fileio`, the tmpfs check did not see tmpfs,
and the KPIs measured RAM.

"Room" is the largest thread count times the largest file size
(`--seq-file-mb`, `--rnd-file-mb`, `--integrity-file-mb`) plus 32 MiB, as
`df` reports it. When no directory qualifies, the usual one is used; with
`--require-non-tmpfs 1` and that directory not on storage the suite SKIPs
and names the options to change. A directory that is given is used as
given; with `--require-non-tmpfs 1` and not on storage it SKIPs, as before
for tmpfs. In file system mode the suite also SKIPs, with the sizes, when the
directory has less free space than that.

---

## Raw Device Mode (USE_RAW=1)

Raw mode uses tiotest `-R` and expects `--tiotest-dir` to be a **block device**:

```sh
./run.sh \
  --out-dir ./tiotest_out_raw \
  --iterations 2 \
  --threads-list "1" \
  --tiotest-bin tiotest \
  --use-raw 1 \
  --tiotest-dir /dev/sda \
  --offset-mb 0 \
  --offset-first 0 \
  --mode-list "seqwr seqrd rndwr rndrd"
```

Options:
- `--offset-mb N` corresponds to `-o N` (offset between threads) when using `-R`
- `--offset-first 1` corresponds to `-O` (apply offset to first thread as well)

> Caution: Raw mode can stress the device. Ensure you are using the correct target block device.

In raw mode, thread i of a run writes at i x (offset + file size) on the
device. The integrity pass (see below) uses at most `--seq-file-mb` per
thread there, so it stays inside the region the sequential KPI runs use.

---

## Random runs

`tiotest -k N` skips test N (0 Write, 1 Random Write, 2 Read, 3 Random
Read). The random runs use `-k 2`: the sequential Write fills each thread's
`--rnd-file-mb` file first, so the random tests work on written data, then
Random Write and Random Read run `--rnd-ops` operations of `--rnd-block`
bytes per thread. `rndwr` and `rndrd` come from the Random Write and Random
Read rows; the Write row of that run is not reported.

Earlier versions ran the random pair with `-k 1 -k 3`, which skips both
random tests, so `rndwr` and `rndrd` were the sequential Write and Read
rates of a 1 MB file. The `rndwr_*` and `rndrd_*` KPIs now measure random
I/O and are expected to be lower; compare them with earlier results and
any baseline file with this in mind.

---

## Tool failures and data integrity

Each tiotest log is checked after its run. A `consistency check failed`
line, an I/O error line (`Error pread()ing to file`, `Tried to read|write N
bytes ... but only ...`), a data file open failure (`<error>: <file>`),
`Unable to start N threads` or `Specified file size too large` makes the
suite FAIL, with the run, the first such line and the log path in the
console. The sequential runs must print the Write and Read rows, and the
random runs the Random Write and Random Read rows, with a nonzero rate.

After the KPI runs, one sequential write+read pass runs with `-c`. tiotest
fills each thread's block with random bytes once and keeps its CRC, then
compares the CRC of every block it reads back. The pass FAILs if tiotest
reports a mismatch or an error, exits nonzero, or does not print both the
Write and Read rows with a nonzero rate. The KPI runs do not use `-c`, so their numbers are
unchanged. When `--consistency 1` is set the KPI runs already check, and the
pass is not run.

As root, when `/proc/sys/vm/drop_caches` is writable and `tiotest -h` lists
it, the pass adds `-F`, so tiotest drops the page cache before each test and
the read-back check reads from the device. tiotest stops a test before any
I/O when that flush fails, so `-F` is left out with a read-only
`/proc/sys`. tiobench 0.3.3, which meta-oe ships, has no `-F`. Without `-F`
the reads may come from the page cache, and the log says why.

With `--terse 1`, tiotest prints `write:`, `rwrite:`, `read:` and `rread:`
lines (MB, seconds, CPU, latency) instead of the result table. The rates and
the row checks then come from those lines: MB / seconds must be nonzero.

Each run also fails on a nonzero tiotest exit status. tiobench 0.3.3 exits 10
or 11 after a `-c` mismatch (`io error: crc read error`); its
`Error writing to file` and `Error read from file` lines are I/O errors.

- `--integrity-check 0|1` (default `1`) - run the integrity pass
- `--integrity-file-mb MB` (default `64`) - file size per thread; the pass
  uses the last entry of `--threads-list` and `--seq-block`

Its log is `$OUT_DIR/tiotest_integrity.log` (`./tiotest_out` by default,
`./logs_Tiotest` under the YAML).

---

## Running Only a Subset of Modes

Example: sequential only

```sh
./run.sh --mode-list "seqwr seqrd"
```

Example: random only

```sh
./run.sh --mode-list "rndwr rndrd"
```

---

## Changing Block Size / File Size

Sequential 1MB block size (per thread 1GB):

```sh
./run.sh --seq-block 1048576 --seq-file-mb 1024
```

Random 4KB blocks, larger file per thread, more ops:

```sh
./run.sh --rnd-block 4096 --rnd-file-mb 64 --rnd-ops 12500
```

---

## Latency Output

Your tiotest supports:
- `-L` hide latency output

Runner control:
- `--hide-latency 1` => adds `-L`
- `--hide-latency 0` => do not add `-L` (latency may be printed if tiotest emits it)

The runner also supports an optional strict check:
- If latency is enabled (hide-latency != 1) and `perf_tiotest_latency_strict_check()` exists in `lib_performance.sh`,
  the run can FAIL if `% >2 sec` or `% >10 sec` becomes non-zero.

---

## Verdict and KPI rows

Without a baseline the verdict is that tiotest ran: every run exited 0 with
no consistency or I/O error, every expected row has a nonzero rate, the
report parsed into rates (a run whose rates do not parse is a FAIL with the
log tail), and the integrity pass matched every block. The rates are not
judged. The log prints, per thread count and mode, a `KPI tiotest` row with
the average MB/s and IOPS, the iteration count, the storage
(`STORAGE <dir> fstype= device= disk= model= rotational=`) and, for the
reads, where they came from: tiotest reads each file right after writing
it, so a dataset (threads x file size) within MemAvailable is read from
the page cache (`source=page-cache (...)`), a larger one from the device.

## Optional Baseline Gating

Gating is opt-in: pass a baseline file and the runner FAILs a KPI average
outside its goal. `tiotest_baseline.conf` is an example; its values were
met only on tmpfs and on UFS 4 class storage, so derive goals for the
storage under test before using it.

- Pass: `--baseline /path/to/tiotest_baseline.conf` (YAML `BASELINE_FILE`)
- Control deviation: `--delta 0.10` (10%)

Example:

```sh
./run.sh \
  --baseline ./tiotest_baseline.conf \
  --delta 0.10
```

If gating fails:
- `.res` will be `Tiotest FAIL`
- exit code `1` (LAVA will still collect logs, and your YAML uses `|| true` if desired)

---

## Output artifacts

All artifacts are written under `--out-dir`:

- `tiotest_summary.txt`: final human-readable summary (also printed to stdout)
- `tiotest_metrics.tsv`: per-iteration machine-readable metrics
- per-metric `.values` files (one value per iteration) used for averaging/gating
- `tiotest_seq_t<threads>_iter<N>.log` and `tiotest_rnd_t<threads>_iter<N>.log`: raw tiotest logs per iteration

### tiotest_metrics.tsv format

`tiotest_metrics.tsv` always has **8 tab-separated columns**:

```
mode   threads   mbps   iops   latavg_ms   latmax_ms   pct_gt2s   pct_gt10s
```

Example:

```
rndrd	4	3127.443	800625	0.003	0.133	0.00000	0.00000
```

## Baseline and gating

With `--baseline FILE` the runner gates measured averages against it (see `tiotest_baseline.conf` for the format).

### Baseline file format

Key-value format compatible with `perf_baseline_get_value()`:

```
# tiotest.<threads>.<metric>.baseline=...
# tiotest.<threads>.<metric>.goal=...
# tiotest.<threads>.<metric>.op=>=|<=|>|<|==

tiotest.1.seqwr_mbps.baseline=180
tiotest.1.seqwr_mbps.goal=180
tiotest.1.seqwr_mbps.op=>=

tiotest.1.seqrd_mbps.baseline=800
tiotest.1.seqrd_mbps.goal=800
tiotest.1.seqrd_mbps.op=>=

tiotest.1.rndwr_mbps.baseline=45
tiotest.1.rndwr_mbps.goal=45
tiotest.1.rndwr_mbps.op=>=

tiotest.1.rndwr_iops.baseline=11000
tiotest.1.rndwr_iops.goal=11000
tiotest.1.rndwr_iops.op=>=

tiotest.1.rndrd_mbps.baseline=50
tiotest.1.rndrd_mbps.goal=50
tiotest.1.rndrd_mbps.op=>=

tiotest.1.rndrd_iops.baseline=12000
tiotest.1.rndrd_iops.goal=12000
tiotest.1.rndrd_iops.op=>=

tiotest.4.seqwr_mbps.baseline=500
tiotest.4.seqwr_mbps.goal=500
tiotest.4.seqwr_mbps.op=>=

tiotest.4.seqrd_mbps.baseline=1200
tiotest.4.seqrd_mbps.goal=1200
tiotest.4.seqrd_mbps.op=>=

tiotest.4.rndwr_mbps.baseline=80
tiotest.4.rndwr_mbps.goal=80
tiotest.4.rndwr_mbps.op=>=

tiotest.4.rndwr_iops.baseline=30000
tiotest.4.rndwr_iops.goal=30000
tiotest.4.rndwr_iops.op=>=

tiotest.4.rndrd_mbps.baseline=90
tiotest.4.rndrd_mbps.goal=90
tiotest.4.rndrd_mbps.op=>=

tiotest.4.rndrd_iops.baseline=32000
tiotest.4.rndrd_iops.goal=32000
tiotest.4.rndrd_iops.op=>=
```

### Goal and delta behavior

If `.goal` is missing, it can be derived from `.baseline` and `ALLOWED_DEVIATION` (delta) depending on the operator:

- `>=` / `>`: `goal = baseline * (1 - delta)`
- `<=` / `<`: `goal = baseline * (1 + delta)`
- `==`: `goal = baseline`

Gating output is logged and also appended to the summary. The summary prints `goal${op}${goal}` so you will see
strings like `goal=>=90` or `goal>90` exactly.

## LAVA Usage

Use the test definition YAML: `Tiotest.yaml`

Typical steps:
- `cd Runner/suites/Performance/Tiotest/`
- Run `./run.sh ...`
- Send `.res` with:
  `Runner/utils/send-to-lava.sh Tiotest.res`

---

## Tips for Stable KPI Numbers

- Use a disk-backed directory (your storage mount, or leave `--tiotest-dir` empty), not tmpfs; on Yocto `/var/tmp` is tmpfs.
- Keep device idle; run 2–3 iterations and compare variance.
- Consider performance governor (`--set-perf-gov 1`) if supported on your platform.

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
| base | runs | `tiotest` from `tiobench` (`packagegroup-qcom-utilities-profile-utils`, `qcom-console-image.bb`) |
| overlay | runs | as base |
| debug | runs | as base |
| RT | runs | as base |
