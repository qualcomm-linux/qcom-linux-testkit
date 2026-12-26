# UFS MCQ mode

Checks that the UFS host controller runs in Multi-Circular Queue (MCQ) mode.
MCQ is defined from UFSHCI 4.0 onwards.

The mode a host is actually using is only visible in what the driver reported
while it set up that host, so the verdict is taken from the kernel log. The
`use_mcq_mode` module parameter and the exposed queue count are not enough on
their own. The parameter is a writable preference, and the queue count can stay
set after MCQ setup fails and the driver falls back to legacy mode.

The test discovers everything at runtime through sysfs:

1. `scan_dmesg_errors` captures the kernel log once, before anything can end
   the run, so a host that fails MCQ setup before it registers a block device
   cannot be hidden as "no UFS".
2. `detect_ufs_partition_block` finds a block device beneath a bound UFS host.
   Without one, the retained log is searched for MCQ initialization failures
   printed by a UFS driver. One makes the test fail, otherwise it skips.
3. `storage_ufs_host_node` walks up from that block device to the bound UFS
   host controller directory, for example `.../1d84000.ufshc`.
4. `storage_ufs_hci_version` reads `ufshci_capabilities/version` from that
   directory and converts it to `<major>.<minor>`. This is the version of the
   host controller, not of the storage device behind it. Below 4.0 the test
   skips.
5. The retained `dmesg_snapshot.log` is searched for lines of this host only,
   using the host directory name such as `1d84000.ufshc`, so another controller
   cannot change the verdict.
6. The last `MCQ configured, nr_queues=N` line of the host gives the number of
   queues the driver set up. `storage_ufs_nr_hw_queues` reads `nr_hw_queues`
   from `<host>/host*/scsi_host/host*/`, and it must equal `N`. No host number
   or address is hard coded.
7. The `use_mcq_mode` module parameter is only logged for diagnosis.

Applicability follows the bound UFS host, not the filesystem that holds the
root partition. Nothing on the device is modified.

## Prerequisites

- Image-provided `cat`, `readlink`, `grep`, `sed`, `tr` and `mktemp`. No package
  installation is attempted.
- A kernel that exposes `ufshci_capabilities/version` for the UFS host.
- Read access to the kernel log, which normally needs root.
- The MCQ probe message must still be in the kernel log buffer. It is printed
  once when the host probes, so a long-running system can lose it.
- No command-line options or external fixtures are required.

## Usage

```sh
cd Runner/suites/Kernel/Baseport/Storage/ufs_mcq_mode_validation
./run.sh
```

## Results

`ufs_mcq_mode_validation.res` is written to the directory the test is run from
and replaces the previous result. Reasons are reported in the console log, not
in the result file. The kernel log snapshot and the host-scoped messages are kept
in a unique `ufs-mcq-mode.*` directory there.

| Result | Condition |
|--------|-----------|
| PASS | The kernel log has an `MCQ configured, nr_queues=N` line for this host, no MCQ configuration failure for it, and `nr_hw_queues` equals `N`. |
| FAIL | The kernel log has an MCQ configuration failure for this host, for example `MCQ mode is disabled`, `MCQ resource not found` or `Failed to map MCQ region`. |
| FAIL | No block device beneath a bound UFS host, but the kernel log has an MCQ initialization failure printed by a UFS driver. This includes `failed to initialize (legacy doorbell mode not supported)`, where MCQ setup failed and the controller has no legacy mode to fall back to. |
| FAIL | The UFS host controller cannot be resolved from the block device. |
| SKIP | No block device beneath a bound UFS host (not a UFS system), and no MCQ initialization failure in the kernel log. |
| SKIP | Unable to verify MCQ mode: no block device beneath a bound UFS host, and the kernel log is unavailable. |
| SKIP | The UFSHCI version is below 4.0. |
| SKIP | Unable to verify MCQ mode: the UFSHCI version cannot be read. |
| SKIP | Unable to verify MCQ mode: the kernel log is unavailable, judged from `DMESG_ACCESS_STATUS`. |
| SKIP | Unable to verify MCQ mode: the kernel log is readable but has no `MCQ configured` line for this host. |
| SKIP | Unable to verify MCQ mode: the queue count in the log does not match `nr_hw_queues`, or `nr_hw_queues` cannot be read. |
| SKIP | A required utility is missing from the image. |

A failure reported by the driver while it set up MCQ is a FAIL even when
`nr_hw_queues` still shows a queue count. When the driver's own messages cannot
be read or are missing, the active mode cannot be established, so the test
reports SKIP with an "unable to verify" reason. It never reports PASS from
`nr_hw_queues` or `use_mcq_mode` alone.

## Cleanup

The test creates only `ufs_mcq_mode_validation.res` and the `ufs-mcq-mode.*`
evidence directory in the run directory, and changes no system state, so no
cleanup is needed.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
