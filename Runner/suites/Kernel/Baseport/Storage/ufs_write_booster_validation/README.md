# UFS Write Booster validation

Checks that UFS Write Booster is turned on while the device is busy and turned
off when there are no I/O requests. The driver switches Write Booster while it
scales the clock up and down: Write Booster is turned on when the gear reaches
the Write Booster gear (HS-G3 by default) and off when the clock scales back
down, so `wb_on` follows the load. The Qualcomm UFS host driver enables this
behaviour.

The test discovers everything at runtime through sysfs:

1. `detect_ufs_partition_block` finds a block device beneath a bound UFS host.
2. `storage_ufs_host_node` walks up from that block device to the bound UFS
   host controller directory, for example `.../1d84000.ufs`.
3. Before any load is generated, `capabilities/write_booster` is read from that
   directory. The kernel reports 1 only when the host driver enables Write
   Booster and the device passes the Write Booster probe, and clears it when the
   probe fails. A value of 0 means the feature is not supported and the test
   skips.
4. `capabilities/clock_scaling` and `clkscale_enable` are read from the same
   directory. `wb_on` only follows the load while clock scaling is active, so
   the test skips when the host does not enable clock scaling (0) or userspace
   switched it off through `clkscale_enable` (0). A missing or unreadable node
   only logs a warning.
5. `wb_on` is read from the same directory. No host number or address is hard
   coded.

## Which host is tested

Only one UFS host is tested: the one that owns the first UFS block device in
sysfs order. The log lists every UFS host found and says which one is tested, so
a second host is never ignored silently. Boards have one UFS host in practice.

All nodes report driver state. Reading them does not send a query to the
device, so the test does not wake a suspended device just to check support or
to poll for the idle state.

The test tries up to `--attempts` times. The first attempt that passes ends the
run with PASS, and a failed attempt is tried again until the attempts are used
up. There is no failure tolerance. Each attempt:

1. Writes `--size-mb` MiB of zeros to a scratch file with `dd` in the
   background. Direct I/O (`oflag=direct`) is used when `dd` and the filesystem
   accept it, otherwise `conv=fsync`.
2. Samples `wb_on` continuously while `dd` runs. The load phase passes when `1`
   is read at least once.
3. Runs `sync`, removes the scratch file and polls `wb_on` once a second for up
   to `--idle-timeout` seconds. The idle phase passes when `0` is read.

Nothing on the device is modified apart from the scratch file. A kernel log scan
for UFS errors runs before the first attempt and after the last one, and only
errors that appear in between count.

## Prerequisites

- Image-provided `dd`, `readlink`, `awk`, `mktemp`, `wc`, `cat`, `grep`, `tr`,
  `df`, `sync`, `sleep`, `kill`, `date` and `rm`. No package installation is
  attempted.
- A kernel that exposes `capabilities/write_booster`, `capabilities/clock_scaling`
  and `wb_on` for the UFS host.
- Root access to read the kernel log.
- A directory on a UFS-backed filesystem with at least `--size-mb` MiB plus
  64 MiB free. The current directory is used unless `--work-dir` is given.

## Usage

```sh
cd Runner/suites/Kernel/Baseport/Storage/ufs_write_booster_validation
./run.sh
./run.sh --attempts 3 --size-mb 512
./run.sh --idle-timeout 60 --work-dir /data
```

| Option | Default | Meaning |
|--------|---------|---------|
| `--attempts N` | 5 | Maximum tries, the test passes on the first good one. |
| `--size-mb MB` | 1024 | Data written per attempt to generate load. |
| `--idle-timeout SEC` | 30 | Time allowed for `wb_on` to return to 0 after the load. |
| `--io-timeout SEC` | 300 | Time allowed for each load write. |
| `--work-dir DIR` | current directory | UFS-backed directory for the scratch file. |

The LAVA definition passes `ATTEMPTS`, `SIZE_MB`, `IDLE_TIMEOUT`, `IO_TIMEOUT`
and `WORK_DIR`. Set `WORK_DIR` when the test checkout is not on UFS, because the
test can only skip there.

A first-try pass writes `--size-mb` MiB once. The worst case writes it
`--attempts` times. The scratch file is removed after every attempt.

## Results

`ufs_write_booster_validation.res` is written to the directory the test is run
from and replaces the previous result. Reasons are reported in the console log,
not in the result file. Per-attempt `dd` output and the kernel log scans are kept
in a unique `results/ufs_write_booster_validation/run-*` directory there.

| Result | Condition |
|--------|-----------|
| PASS | One attempt passed, and no new UFS kernel errors appeared during the run. |
| FAIL | All `--attempts` attempts failed. An attempt fails when `wb_on` was never 1 under load, did not return to 0 when idle, or the load write failed or timed out. |
| FAIL | New UFS errors appeared in the kernel log during the run, or the kernel log is unavailable. |
| FAIL | No block device beneath a bound UFS host, but the kernel log has UFS errors, for example a host that failed to probe. |
| FAIL | The UFS host cannot be resolved, or Write Booster is supported but `wb_on` is missing or unreadable. |
| FAIL | An option value is invalid, or the work directory is missing or not writable. |
| SKIP | No block device beneath a bound UFS host (not a UFS system), and no UFS errors in the kernel log. |
| SKIP | Write Booster is not supported: `capabilities/write_booster` is 0. |
| SKIP | Unable to verify Write Booster support: `capabilities/write_booster` is missing, unreadable or not 0 or 1. |
| SKIP | The host does not enable clock scaling: `capabilities/clock_scaling` is 0. |
| SKIP | Clock scaling was switched off at run time: `clkscale_enable` is 0. |
| SKIP | The work directory is not proven to be on UFS, or it has too little free space. |
| SKIP | A required utility is missing from the image. |

Several attempts are allowed because the driver decides when Write Booster is
switched and a short load can finish before it is sampled. Use `--attempts 1`
for a single try.

## Cleanup

The scratch directory created under the work directory is removed on exit,
including on interrupt, and a running writer is stopped. The result file and the
`results/ufs_write_booster_validation/run-*` evidence directory remain in the
run directory.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
