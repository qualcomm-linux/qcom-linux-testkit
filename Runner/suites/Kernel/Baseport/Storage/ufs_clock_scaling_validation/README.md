# UFS clock scaling validation

Checks that the UFS clock scales up while the device is busy and scales back
down to its minimum when there are no I/O requests. The UFS host driver
registers a devfreq device for the controller clocks, and its governor raises
the frequency with the load.

The test discovers everything at runtime through sysfs:

1. `detect_ufs_partition_block` finds a block device beneath a bound UFS host.
2. `storage_ufs_host_node` walks up from that block device to the bound UFS
   host controller directory, for example `.../1d84000.ufs`.
3. Before any load is generated, `capabilities/clock_scaling` is read from that
   directory. The kernel prints the capability bit, so any non-zero value
   (for example 4) means clock scaling is enabled. A value of 0 means the host
   does not enable it and the test skips.
4. `clkscale_enable` is read from the same directory. Userspace can write 0 to
   it, which makes the driver suspend devfreq and hold the clock at its
   maximum, so the clock can never come back down. The test skips in that case
   because it is a setting and not a defect. A missing or unreadable node only
   logs a warning.
5. The devfreq node under `<host>/devfreq/*` that has `cur_freq`, `min_freq` and
   `max_freq` is used. `min_freq` and `max_freq` are read once. No host number,
   address or devfreq name is hard coded.
6. The test skips when the range is pinned (`min_freq` is not below
   `max_freq`) or the governor is `performance`, `powersave` or `userspace`,
   because the clock then does not follow the load.

## Which host is tested

Only one UFS host is tested: the one that owns the first UFS block device in
sysfs order. The log lists every UFS host found and says which one is tested, so
a second host is never ignored silently. Boards have one UFS host in practice.

Every node read is cached driver state. Reading them does not send a query to
the device, so the test does not wake a suspended device just to check support
or to poll for the idle state.

The test tries up to `--attempts` times. The first attempt that passes ends the
run with PASS, and a failed attempt is tried again until the attempts are used
up. There is no failure tolerance. Each attempt:

1. Writes `--size-mb` MiB of zeros to a scratch file with `dd` in the
   background. Direct I/O (`oflag=direct`) is used when `dd` and the filesystem
   accept it, otherwise `conv=fsync`.
2. Samples `cur_freq` continuously while `dd` runs. The load phase passes when a
   value above `min_freq` is read at least once.
3. Runs `sync`, removes the scratch file and polls `cur_freq` once a second for
   up to `--idle-timeout` seconds. The idle phase passes when `min_freq` is
   read.

Nothing on the device is modified apart from the scratch file. A kernel log scan
for UFS errors runs before the first attempt and after the last one, and only
errors that appear in between count.

## Prerequisites

- Image-provided `dd`, `readlink`, `awk`, `mktemp`, `wc`, `cat`, `grep`, `tr`,
  `df`, `sync`, `sleep`, `kill`, `date` and `rm`. No package installation is
  attempted.
- A kernel that exposes `capabilities/clock_scaling` and the devfreq node for
  the UFS host, with a governor that scales with the load, for example
  `simple_ondemand`.
- Root access to read the kernel log.
- A directory on a UFS-backed filesystem with at least `--size-mb` MiB plus
  64 MiB free. The current directory is used unless `--work-dir` is given.

## Usage

```sh
cd Runner/suites/Kernel/Baseport/Storage/ufs_clock_scaling_validation
./run.sh
./run.sh --attempts 3 --size-mb 512
./run.sh --idle-timeout 60 --work-dir /data
```

| Option | Default | Meaning |
|--------|---------|---------|
| `--attempts N` | 5 | Maximum tries, the test passes on the first good one. |
| `--size-mb MB` | 1024 | Data written per attempt to generate load. |
| `--idle-timeout SEC` | 30 | Time allowed for the clock to return to `min_freq` after the load. |
| `--io-timeout SEC` | 300 | Time allowed for each load write. |
| `--work-dir DIR` | current directory | UFS-backed directory for the scratch file. |

The LAVA definition passes `ATTEMPTS`, `SIZE_MB`, `IDLE_TIMEOUT`, `IO_TIMEOUT`
and `WORK_DIR`. Set `WORK_DIR` when the test checkout is not on UFS, because the
test can only skip there.

A first-try pass writes `--size-mb` MiB once. The worst case writes it
`--attempts` times. The scratch file is removed after every attempt.

## Results

`ufs_clock_scaling_validation.res` is written to the directory the test is run
from and replaces the previous result. Reasons are reported in the console log,
not in the result file. Per-attempt `dd` output and the kernel log scans are kept
in a unique `results/ufs_clock_scaling_validation/run-*` directory there.

| Result | Condition |
|--------|-----------|
| PASS | One attempt passed, and no new UFS kernel errors appeared during the run. |
| FAIL | All `--attempts` attempts failed. An attempt fails when `cur_freq` never rose above `min_freq` under load, did not return to `min_freq` when idle, or the load write failed or timed out. |
| FAIL | New UFS errors appeared in the kernel log during the run, or the kernel log is unavailable. |
| FAIL | No block device beneath a bound UFS host, but the kernel log has UFS errors, for example a host that failed to probe. |
| FAIL | The UFS host cannot be resolved, clock scaling is enabled but the devfreq node is missing, or `min_freq` and `max_freq` are not numbers. |
| FAIL | An option value is invalid, or the work directory is missing or not writable. |
| SKIP | No block device beneath a bound UFS host (not a UFS system), and no UFS errors in the kernel log. |
| SKIP | The host does not enable clock scaling: `capabilities/clock_scaling` is 0. |
| SKIP | Clock scaling was switched off at run time: `clkscale_enable` is 0. |
| SKIP | Unable to verify clock scaling: the devfreq node is missing and `capabilities/clock_scaling` is unreadable. |
| SKIP | The frequency range is pinned (`min_freq` is not below `max_freq`) or the governor is `performance`, `powersave` or `userspace`. |
| SKIP | The work directory is not proven to be on UFS, or it has too little free space. |
| SKIP | A required utility is missing from the image. |

Several attempts are allowed because the governor samples the load at a fixed
interval and a short load can finish before the clock is scaled. Use
`--attempts 1` for a single try.

## Cleanup

The scratch directory created under the work directory is removed on exit,
including on interrupt, and a running writer is stopped. The result file and the
`results/ufs_clock_scaling_validation/run-*` evidence directory remain in the
run directory.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
