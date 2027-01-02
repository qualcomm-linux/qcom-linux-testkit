# UFS gear and lane validation

Checks that the UFS link scales up to a high gear while the device is busy, and
scales back down when it is idle. A gear or lane count can be required with
`--expected-gear` and `--expected-lanes`.

The test discovers everything at runtime through sysfs:

1. `detect_ufs_partition_block` finds a block device beneath a bound UFS host.
2. `storage_ufs_host_node` walks up from that block device to the bound UFS
   host controller directory, for example `.../1d84000.ufshc`.
3. `capabilities/clock_scaling` is read from the host directory. A value of 0
   means the host driver does not enable clock scaling, so the gear never
   scales, and the test skips.
4. Unless `--expected-gear` is given, `storage_ufs_spec_version` and
   `storage_ufs_max_gear` derive the highest HS gear from the UFS specification
   version: 4.x gives HS_GEAR5, 3.x gives HS_GEAR4 and 2.x gives HS_GEAR3.
5. `storage_ufs_power_info` reads `power_info/gear` and `power_info/lane` from
   the host directory. No host number or address is hard coded.

## What is required and what is only reported

The default gear is the ceiling of the **storage device**, taken from its
specification version. The link actually runs at the lower of what the host and
the device support, and the kernel does not expose the host limit in sysfs. A
healthy board whose host negotiates a lower gear, or whose host has a single
lane, would otherwise fail for a reason the test cannot see. So:

| | Not given (default) | Given |
|---|---|---|
| Gear | Reaching the device ceiling is a PASS. Missing it is a SKIP, not a FAIL. | `--expected-gear N` must be reached, a miss is a FAIL. |
| Lanes | The lane count is reported and not enforced. | `--expected-lanes N` must be seen, a mismatch is a FAIL. |

Failures that do not depend on the host limit stay failures in both modes: the
gear not scaling back down when idle, the load write failing or timing out, and
new UFS kernel errors.

The test tries up to `--attempts` times. The first attempt that passes ends the
run with PASS, and a failed attempt is tried again until the attempts are used
up. There is no failure tolerance. Each attempt:

1. Writes `--size-mb` MiB of zeros to a scratch file with `dd` in the
   background. Direct I/O (`oflag=direct`) is used when `dd` and the filesystem
   accept it, otherwise `conv=fsync`.
2. Samples `gear` and `lane` continuously while `dd` runs. The load phase
   passes when the gear read equals `HS_GEAR<expected>` at least once. The lane
   count is the one seen at the highest gear. It must equal `--expected-lanes`
   when that option is given and is only reported otherwise.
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
./run.sh --expected-gear 4 --expected-lanes 2 --work-dir /data
```

| Option | Default | Meaning |
|--------|---------|---------|
| `--attempts N` | 5 | Maximum tries, the test passes on the first good one. |
| `--size-mb MB` | 1024 | Data written per attempt to generate load. |
| `--expected-gear N` | device ceiling from the UFS spec | HS gear that must be reached under load. A miss is a FAIL when the option is given, and a SKIP when it is not. |
| `--expected-lanes N` | not enforced | Lane count that must be seen under load. A mismatch is a FAIL. |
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
| FAIL | An attempt failed and none passed. An attempt fails when the gear given with `--expected-gear` or the lane count given with `--expected-lanes` was not reached, the gear did not scale down when idle, or the load write failed or timed out. |
| FAIL | New UFS errors appeared in the kernel log during the run, or the kernel log is unavailable. |
| FAIL | No block device beneath a bound UFS host, but the kernel log has UFS errors, for example a host that failed to probe. |
| FAIL | The UFS host cannot be resolved, or `power_info/gear` or `power_info/lane` is missing. |
| FAIL | An option value is invalid, or the work directory is missing or not writable. |
| SKIP | No block device beneath a bound UFS host (not a UFS system), and no UFS kernel errors in the kernel log. |
| SKIP | The host does not enable clock scaling (`capabilities/clock_scaling` is 0). |
| SKIP | Unable to verify the gear: without `--expected-gear`, the device ceiling was not reached in any attempt and nothing else failed. The host limit is unknown. |
| SKIP | Unable to verify the gear: without `--expected-gear`, the spec version cannot be read or has no known ceiling. |
| SKIP | The work directory is not proven to be on UFS, or it has too little free space. |
| SKIP | A required utility is missing from the image. |

A UFS device whose kernel does not expose `power_info` is reported as FAIL because
the expected evidence is missing on an applicable device. If some attempts failed
and none passed, the result is FAIL even if other attempts were inconclusive.
Several attempts are
allowed because the driver chooses the gear and a short load can miss the
scale-up window. Use `--attempts 1` for a single try.

## Cleanup

The scratch directory created under the work directory is removed on exit,
including on interrupt, and a running writer is stopped. The result file and the
`ufs-gear-lane.*` evidence directory remain in the run directory.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
