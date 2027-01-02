# NVMe link speed and width validation

Checks that the PCIe link of every NVMe controller trained to the best speed
and width that the drive and its upstream port both support. A link that
trained lower, for example Gen4 x4 hardware that came up at Gen3 or x2, still
works but gives up throughput, and nothing else reports it. It works for an
NVMe device that holds the root file system (boot) and for a secondary one, and
for a system that has both.

The test only reads sysfs. It does not touch the drive, and needs neither
`lspci` nor `nvme-cli`.

## What it checks

Everything is discovered at runtime, so no controller name or PCI address is
hard coded.

1. Every controller in `/sys/class/nvme` is considered, in turn. A controller
   whose transport is not `pcie` (for example `tcp`) has no PCIe link and is
   skipped.
2. The PCI function behind the controller is the endpoint, and its parent
   directory in sysfs is the upstream port (a root port or a switch port).
3. The link can only train to what both ends support, so the expected speed is
   the lower of the endpoint's `max_link_speed` and the port's, and the expected
   width is the lower of the two `max_link_width` values. When the upstream port
   reports no maximum, the endpoint's own maximum is used.
4. The negotiated `current_link_speed` and `current_link_width` of the endpoint
   must equal the expected speed and width. A link below it fails, so a real
   downgrade is caught, while a drive in a slot that limits the link does not
   fail.
5. The role of each controller (`boot` when the disk that holds `/` is one of
   its namespaces, `secondary` otherwise), the PCI function and the values read
   are logged.

An existing PCIe suite collects link values of all PCI devices as inventory. This
test is the one that fails when an NVMe link is below what it should be.

## Prerequisites

- Image-provided `cat`, `readlink`, `awk`, `tr`, `mktemp` and `date`. No package
  installation is attempted.
- A kernel that exposes the PCIe link attributes for the NVMe function and its
  upstream port.

## Usage

```sh
cd Runner/suites/Kernel/Baseport/Storage/nvme_link_speed_width_validation
./run.sh
./run.sh --help
```

The test takes no other option. The LAVA definition runs it as is.

## Results

`nvme_link_speed_width_validation.res` is written to the directory the test is
run from and replaces the previous result. Reasons are reported in the console
log, not in the result file. One result is recorded per PCIe controller.

| Result | Condition |
|--------|-----------|
| PASS | Every PCIe controller's link speed and width equal the expected values. |
| FAIL | The link speed or width of a controller differs from the expected value, which is the lower maximum of the drive and its upstream port. |
| FAIL | A link attribute of a PCIe controller is missing or has no number, for example an unknown speed. |
| FAIL | An option is not recognised. |
| SKIP | No NVMe controller is registered. |
| SKIP | No controller uses the PCIe transport. |
| SKIP | A required utility is missing from the image. |

## Cleanup

Nothing is changed on the device and no file is created beyond the result file.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
