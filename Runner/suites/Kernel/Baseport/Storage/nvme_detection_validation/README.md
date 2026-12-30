# NVMe detection validation

Checks that the kernel detected every NVMe controller, that each controller is
live with its namespaces registered, and that the kernel log has no NVMe errors.
It works for an NVMe device that holds the root file system (boot) and for an
NVMe device that does not (secondary, for example an external drive on a PCIe
slot), and for a system that has both.

The test only reads sysfs, `/proc` and the kernel log. It does not mount, write,
format or partition anything, and needs no `nvme-cli`.

## What it checks

Everything is discovered at runtime, so no controller name, PCI address or
device node is hard coded.

1. Every controller in `/sys/class/nvme` is checked, in turn. Its transport and
   model are logged.
2. `state` must be `live`, which the kernel reports once the controller is set
   up and serving I/O.
3. At least one namespace block device (for example `nvme0n1`) must be
   registered for the controller, with or without native multipath. The
   partitions of each namespace are logged. They do not decide the verdict, so a
   namespace without partitions passes.
4. The role of each controller is logged. A controller is `boot` when the disk
   that holds `/` is one of its namespaces (also through a device-mapper or md
   layer), and `secondary` otherwise. For a boot controller the root partition,
   its file system and the `root=` kernel command line argument are logged.
5. The kernel log is scanned for non-benign errors from the NVMe driver (the
   `nvme`, `nvme_core` and `nvmeXnY` messages). Errors since boot count, because
   detection happens at boot and there is no load phase to compare against.

The detection messages of each namespace are looked up in the kernel log as
supporting evidence. The boot messages can have rotated on a device that has
been up for a long time, so a missing message is only a warning. The sysfs
state is authoritative.

## Prerequisites

- Image-provided `cat`, `readlink`, `grep`, `tr`, `mktemp` and `date`. No
  package installation is attempted.
- Permission to read the kernel log (normally root).

## Usage

```sh
cd Runner/suites/Kernel/Baseport/Storage/nvme_detection_validation
./run.sh
./run.sh --help
```

The test takes no other option. The LAVA definition runs it as is.

## Results

`nvme_detection_validation.res` is written to the directory the test is run from
and replaces the previous result. Reasons are reported in the console log, not in
the result file. The kernel log snapshot and the errors found are kept in a unique
`results/nvme_detection_validation/run-*` directory there.

One result is recorded per controller, plus one for the kernel log.

| Result | Condition |
|--------|-----------|
| PASS | Every controller is live with at least one registered namespace, and the kernel log has no NVMe errors. |
| FAIL | A controller's `state` is not `live`, or it has no registered namespace. |
| FAIL | NVMe errors are present in the kernel log. |
| FAIL | The kernel log is unavailable while a controller exists, because errors could not be ruled out. |
| FAIL | No controller is registered, but the kernel log has NVMe errors, for example a controller that failed to probe. |
| FAIL | An option is not recognised. |
| SKIP | No NVMe controller is registered and the kernel log has no NVMe errors, so the system has no NVMe device. |
| SKIP | No NVMe controller is registered and the kernel log is unavailable, so a failed probe cannot be ruled out. |
| SKIP | A required utility is missing from the image. |

## Cleanup

Nothing is changed on the device. Only the result file and the evidence
directory remain in the run directory.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
