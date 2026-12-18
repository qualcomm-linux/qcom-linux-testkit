# UFS gear and lane validation

Checks that the UFS link scales up to the highest gear and the expected lane
count while the device is busy, and scales back down when it is idle.

The test discovers everything at runtime through sysfs:

1. `detect_ufs_partition_block` finds a block device beneath a bound UFS host.
2. `storage_ufs_host_node` walks up from that block device to the bound UFS
   host controller directory, for example `.../1d84000.ufshc`.
3. Unless `--expected-gear` is given, `storage_ufs_spec_version` and
   `storage_ufs_max_gear` derive the highest HS gear from the UFS specification
   version: 4.x gives HS_GEAR5, 3.x gives HS_GEAR4 and 2.x gives HS_GEAR3.
4. `storage_ufs_power_info` reads `power_info/gear` and `power_info/lane` from
   the host directory. No host number or address is hard coded.

The test tries up to `--attempts` times. The first attempt that passes ends the
run with PASS, and a failed attempt is tried again until the attempts are used
up. There is no failure tolerance. Each attempt:

1. Writes `--size-mb` MiB of zeros to a scratch file with `dd` in the
   background. Direct I/O (`oflag=direct`) is used when `dd` and the filesystem
   accept it, otherwise `conv=fsync`.
2. Samples `gear` and `lane` continuously while `dd` runs. The load phase
   passes when the gear read equals `HS_GEAR<expected>` at least once and the
   lane count read at that moment equals the expected lane count.
3. Runs `sync`, removes the scratch file and polls `gear` once a second for up
   to `--idle-timeout` seconds. The idle phase passes when the gear drops to
   `HS_GEAR1`, or to `HS_GEAR1` or `HS_GEAR2` when the load gear is above 2.

Nothing on the device is modified apart from the scratch file. A kernel log scan
for UFS errors runs before the first attempt and after the last one, and only
errors that appear in between count.

## Prerequisites

- Image-provided `dd`, `readlink`, `awk`, `mktemp`, `wc`, `cat`, `grep`, `tr`,
  `df`, `sync`, `sleep`, `kill`, `date` and `rm`. No package installation is
  attempted.
- A kernel that exposes `power_info/gear` and `power_info/lane` for the UFS host.
- Root access to read the kernel log.
- A directory on a UFS-backed filesystem with at least `--size-mb` MiB plus
  64 MiB free. The current directory is used unless `--work-dir` is given.

## Usage

```sh
cd Runner/suites/Kernel/Baseport/Storage/ufs_gear_lane_validation
./run.sh
./run.sh --attempts 3 --size-mb 512
./run.sh --expected-gear 4 --work-dir /data
```

| Option | Default | Meaning |
|--------|---------|---------|
| `--attempts N` | 5 | Maximum tries, the test passes on the first good one. |
| `--size-mb MB` | 1024 | Data written per attempt to generate load. |
| `--expected-gear N` | from UFS spec | HS gear expected under load. |
| `--expected-lanes N` | 2 | Lane count expected under load. |
| `--idle-timeout SEC` | 30 | Time allowed for the gear to drop after the load. |
| `--io-timeout SEC` | 300 | Time allowed for each load write. |
| `--work-dir DIR` | current directory | UFS-backed directory for the scratch file. |

A first-try pass writes `--size-mb` MiB once. The worst case writes it
`--attempts` times. The scratch file is removed after every attempt.

## Results

`ufs_gear_lane_validation.res` is written to the directory the test is run from
and replaces the previous result. Reasons are reported in the console log, not
in the result file. Per-attempt `dd` output and the kernel log scans are kept
in a unique `ufs-gear-lane.*` directory there.

| Result | Condition |
|--------|-----------|
| PASS | One attempt passed, and no new UFS kernel errors appeared during the run. |
| FAIL | All `--attempts` attempts failed. An attempt fails when the load gear or lane count was not reached, the gear did not scale down, or the load write failed or timed out. |
| FAIL | New UFS errors appeared in the kernel log during the run, or the kernel log is unavailable. |
| FAIL | No block device beneath a bound UFS host, but the kernel log has UFS errors, for example a host that failed to probe. |
| FAIL | The UFS host cannot be resolved, the spec version cannot be read or mapped without `--expected-gear`, or `power_info/gear` or `power_info/lane` is missing. |
| FAIL | An option value is invalid, or the work directory is missing or not writable. |
| SKIP | No block device beneath a bound UFS host (not a UFS system), and no UFS kernel errors in the kernel log. |
| SKIP | The work directory is not proven to be on UFS, or it has too little free space. |
| SKIP | A required utility is missing from the image. |

A UFS device whose kernel does not expose `power_info` is reported as FAIL because
the expected evidence is missing on an applicable device. Several attempts are
allowed because the driver chooses the gear and a short load can miss the
scale-up window. Use `--attempts 1` for a single try.

## Cleanup

The scratch directory created under the work directory is removed on exit,
including on interrupt, and a running writer is stopped. The result file and the
`ufs-gear-lane.*` evidence directory remain in the run directory.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
