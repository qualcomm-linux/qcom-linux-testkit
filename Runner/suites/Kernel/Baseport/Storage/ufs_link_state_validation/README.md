# UFS link state validation

Checks that the UFS link is ACTIVE while the device is busy and enters
HIBERN8 when there are no I/O requests.

The test discovers everything at runtime through sysfs:

1. `detect_ufs_partition_block` finds a block device beneath a bound UFS host.
2. A small function in `run.sh` resolves the sysfs path of that block device and
   walks up to the nearest directory that holds `power_info/link_state`, which
   is the UFS host controller directory, for example `.../1d84000.ufshc`. The
   suite needs no helper beyond those already in `functestlib.sh`.
3. Before any load, the runtime PM settings of that host are read: the idle
   target `rpm_target_link_state`, `rpm_lvl` and `power/control`. They report
   driver state and do not send a query to the device.
4. `power_info/link_state` is read from that directory. No host number or
   address is hard coded.

## When HIBERN8 is expected

`power_info/link_state` reports the link state the driver tracks, and it only
becomes HIBERN8 when runtime PM suspends the host and the configured runtime PM
level (`rpm_lvl`) targets a HIBERN8 link. A healthy board configured otherwise
never idles to HIBERN8, so the test checks this first and does not fail it:

- `rpm_target_link_state` is not `HIBERN8` (for example `ACTIVE` or `OFF`): the
  test skips and prints the value.
- `power/control` of the host is `on` (runtime PM held on): the test skips.
- Either node is unreadable: the test continues with a warning.

When the idle step fails, the failure message includes
`rpm_target_link_state`, `rpm_lvl` and `power/control`, so the cause can be read
from the log.

## Which host is tested

Only one UFS host is tested: the one that owns the first UFS block device in
sysfs order. The log lists every UFS host found and says which one is tested, so
a second host is never ignored silently. Boards have one UFS host in practice.

The test tries up to `--attempts` times. The first attempt that passes ends the
run with PASS, and a failed attempt is tried again until the attempts are used
up. There is no failure tolerance. Each attempt:

1. Writes `--size-mb` MiB of zeros to a scratch file with `dd` in the
   background. Direct I/O (`oflag=direct`) is used when `dd` and the filesystem
   accept it, otherwise `conv=fsync`.
2. Samples `link_state` continuously while `dd` runs. The load phase passes
   when a state containing `ACTIVE` is read at least once.
3. Runs `sync`, removes the scratch file and polls `link_state` once a second
   for up to `--idle-timeout` seconds. The idle phase passes when a state
   containing `HIBERN8` is read.

Nothing on the device is modified apart from the scratch file. A kernel log scan
for UFS errors runs before the first attempt and after the last one, and only
errors that appear in between count.

## Prerequisites

- Image-provided `dd`, `readlink`, `awk`, `mktemp`, `wc`, `cat`, `grep`, `tr`,
  `df`, `sync`, `sleep`, `kill`, `date` and `rm`. No package installation is
  attempted.
- A kernel that exposes `power_info/link_state` for the UFS host. The runtime
  PM nodes `rpm_target_link_state`, `rpm_lvl` and `power/control` are used when
  present.
- Root access to read the kernel log.
- A directory on a UFS-backed filesystem with at least `--size-mb` MiB plus
  64 MiB free. The current directory is used unless `--work-dir` is given.

## Usage

```sh
cd Runner/suites/Kernel/Baseport/Storage/ufs_link_state_validation
./run.sh
./run.sh --attempts 3 --size-mb 512
./run.sh --idle-timeout 60 --work-dir /data
```

| Option | Default | Meaning |
|--------|---------|---------|
| `--attempts N` | 5 | Maximum tries, the test passes on the first good one. |
| `--size-mb MB` | 1024 | Data written per attempt to generate load. |
| `--idle-timeout SEC` | 30 | Time allowed for the link to reach HIBERN8 after the load. |
| `--io-timeout SEC` | 300 | Time allowed for each load write. |
| `--work-dir DIR` | current directory | UFS-backed directory for the scratch file. |

The LAVA definition passes `ATTEMPTS`, `SIZE_MB`, `IDLE_TIMEOUT`, `IO_TIMEOUT`
and `WORK_DIR`. Set `WORK_DIR` when the test checkout is not on UFS, because the
test can only skip there.

A first-try pass writes `--size-mb` MiB once. The worst case writes it
`--attempts` times. The scratch file is removed after every attempt.

## Results

`ufs_link_state_validation.res` is written to the directory the test is run from
and replaces the previous result. Reasons are reported in the console log, not
in the result file. Per-attempt `dd` output and the kernel log scans are kept
in a unique `ufs-link-state.*` directory there.

| Result | Condition |
|--------|-----------|
| PASS | One attempt passed, and no new UFS kernel errors appeared during the run. |
| FAIL | All `--attempts` attempts failed. An attempt fails when the link was never ACTIVE under load, did not reach HIBERN8 when idle, or the load write failed or timed out. |
| FAIL | New UFS errors appeared in the kernel log during the run, or the kernel log is unavailable. |
| FAIL | No block device beneath a bound UFS host, but the kernel log has UFS errors, for example a host that failed to probe. |
| FAIL | The UFS host cannot be resolved, or `power_info/link_state` is missing or unreadable. |
| FAIL | An option value is invalid, or the work directory is missing or not writable. |
| SKIP | No block device beneath a bound UFS host (not a UFS system), and no UFS errors in the kernel log. |
| SKIP | HIBERN8 is not the configured idle target: `rpm_target_link_state` is not `HIBERN8`. |
| SKIP | Runtime PM is held on: `power/control` of the host is `on`. |
| SKIP | The work directory is not proven to be on UFS, or it has too little free space. |
| SKIP | A required utility is missing from the image. |

A UFS device whose kernel does not expose `power_info/link_state` is reported as
FAIL because the expected evidence is missing on an applicable device. Several
attempts are allowed because the driver decides when the link changes state and
a short load can finish before it is sampled. Use `--attempts 1` for a single try.

## Cleanup

The scratch directory created under the work directory is removed on exit,
including on interrupt, and a running writer is stopped. The result file and the
`ufs-link-state.*` evidence directory remain in the run directory.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
