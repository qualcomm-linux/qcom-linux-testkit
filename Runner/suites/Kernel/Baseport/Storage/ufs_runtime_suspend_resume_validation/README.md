# UFS runtime suspend and resume validation

Checks that the UFS host controller takes part in runtime power management: it
runtime suspends when there are no I/O requests, resumes to serve I/O load, and
runtime suspends again when the load ends.

The test discovers everything at runtime through sysfs:

1. `detect_ufs_partition_block` finds a block device beneath a bound UFS host.
2. `storage_ufs_host_node` walks up from that block device to the bound UFS
   host controller directory, for example `.../1d84000.ufs`.
3. Before any load is generated, `power/runtime_status` and `power/control` are
   read from that directory. The test skips when the status is `unsupported`,
   missing or unreadable, or when `power/control` is not `auto`, because the
   kernel is then not allowed to suspend the host. The test fails when the
   status is `error`, which the kernel reports after a runtime suspend or
   resume failed. No host number or address is hard coded.

## Which host is tested

Only one UFS host is tested: the one that owns the first UFS block device in
sysfs order. The log lists every UFS host found and says which one is tested, so
a second host is never ignored silently. Boards have one UFS host in practice.

`power/runtime_status` is the kernel's cached runtime PM state. Reading it does
not send a query to the device, so the test does not wake a suspended device
just to look at its state.

The test tries up to `--attempts` times. The first attempt that passes ends the
run with PASS, and a failed attempt is tried again until the attempts are used
up. There is no failure tolerance. Each attempt is one full suspend, resume and
suspend cycle:

1. Waits up to `--idle-timeout` seconds for the host to be `suspended`. A load
   that starts on a suspended host is the only one that proves a resume, so the
   attempt fails when the host does not suspend.
2. Writes `--size-mb` MiB of zeros to a scratch file with `dd` in the
   background. Direct I/O (`oflag=direct`) is used when `dd` and the filesystem
   accept it, otherwise `conv=fsync`.
3. Samples `power/runtime_status` continuously while `dd` runs. The load phase
   passes when `active` is read at least once, which means the host resumed.
4. Runs `sync`, removes the scratch file and polls `power/runtime_status` once a
   second for up to `--idle-timeout` seconds. The idle phase passes when
   `suspended` is read.

Nothing on the device is modified apart from the scratch file. A kernel log scan
for UFS errors runs before the first attempt and after the last one, and only
errors that appear in between count.

## Prerequisites

- Image-provided `dd`, `readlink`, `awk`, `mktemp`, `wc`, `cat`, `grep`, `tr`,
  `df`, `sync`, `sleep`, `kill`, `date` and `rm`. No package installation is
  attempted.
- A kernel with runtime PM for the UFS host (`power/runtime_status` and
  `power/control` set to `auto`).
- Root access to read the kernel log.
- A directory on a UFS-backed filesystem with at least `--size-mb` MiB plus
  64 MiB free. The current directory is used unless `--work-dir` is given.
- No other process keeping the UFS device busy, because the host cannot suspend
  while it is in use.

## Usage

```sh
cd Runner/suites/Kernel/Baseport/Storage/ufs_runtime_suspend_resume_validation
./run.sh
./run.sh --attempts 3 --size-mb 512
./run.sh --idle-timeout 60 --work-dir /data
```

| Option | Default | Meaning |
|--------|---------|---------|
| `--attempts N` | 5 | Maximum tries, the test passes on the first good one. |
| `--size-mb MB` | 1024 | Data written per attempt to generate load. |
| `--idle-timeout SEC` | 30 | Time allowed for the host to suspend, before the load and after it. |
| `--io-timeout SEC` | 300 | Time allowed for each load write. |
| `--work-dir DIR` | current directory | UFS-backed directory for the scratch file. |

The LAVA definition passes `ATTEMPTS`, `SIZE_MB`, `IDLE_TIMEOUT`, `IO_TIMEOUT`
and `WORK_DIR`. Set `WORK_DIR` when the test checkout is not on UFS, because the
test can only skip there.

A first-try pass writes `--size-mb` MiB once. The worst case writes it
`--attempts` times. The scratch file is removed after every attempt.

## Results

`ufs_runtime_suspend_resume_validation.res` is written to the directory the test
is run from and replaces the previous result. Reasons are reported in the
console log, not in the result file. Per-attempt `dd` output and the kernel log
scans are kept in a unique
`results/ufs_runtime_suspend_resume_validation/run-*` directory there.

| Result | Condition |
|--------|-----------|
| PASS | One attempt passed, and no new UFS kernel errors appeared during the run. |
| FAIL | All `--attempts` attempts failed. An attempt fails when the host did not suspend before the load, `power/runtime_status` was never `active` under load, did not return to `suspended` when idle, or the load write failed or timed out. |
| FAIL | New UFS errors appeared in the kernel log during the run, or the kernel log is unavailable. |
| FAIL | No block device beneath a bound UFS host, but the kernel log has UFS errors, for example a host that failed to probe. |
| FAIL | The UFS host cannot be resolved. |
| FAIL | `power/runtime_status` is `error`: an earlier runtime suspend or resume failed. |
| FAIL | An option value is invalid, or the work directory is missing or not writable. |
| SKIP | No block device beneath a bound UFS host (not a UFS system), and no UFS errors in the kernel log. |
| SKIP | Runtime PM is not supported: `power/runtime_status` reports `unsupported`. |
| SKIP | Unable to verify runtime PM: `power/runtime_status` is missing, unreadable or not a known state. |
| SKIP | Runtime PM is not enabled: `power/control` is not `auto`. |
| SKIP | The work directory is not proven to be on UFS, or it has too little free space. |
| SKIP | A required utility is missing from the image. |

Several attempts are allowed because the host suspends after an autosuspend
delay and background activity on the device can keep it awake for a while. Use
`--attempts 1` for a single try.

## Cleanup

The scratch directory created under the work directory is removed on exit,
including on interrupt, and a running writer is stopped. The result file and the
`results/ufs_runtime_suspend_resume_validation/run-*` evidence directory remain
in the run directory.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
