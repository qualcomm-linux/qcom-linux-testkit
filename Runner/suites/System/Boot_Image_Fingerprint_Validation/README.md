# Boot_Image_Fingerprint_Validation

Check that the board runs the build under test, so that a result is never
attributed to a stale image. The suite is read-only and runs on every image
and distribution.

## What is judged

Always:

1. `/proc/version` is readable, and its `Linux version <release>` agrees with
   `uname -r`.
2. The rootfs ships the module tree of exactly that release,
   `/lib/modules/<release>` or `/usr/lib/modules/<release>` with `modules.dep`.
   A rootfs built for another kernel carries another tree, which is how a
   stale or mixed image shows. A kernel built without `CONFIG_MODULES` needs
   no tree.
3. `/etc/os-release` (or `/usr/lib/os-release`) identifies the rootfs with
   `ID` and a version field (`VERSION_ID`, `VERSION`, `BUILD_ID` or
   `IMAGE_VERSION`).

When the job gives build IDs (parameters, never hardcoded):

| Parameter | Checked against |
| --- | --- |
| `FINGERPRINT` | default for the kernel and rootfs IDs |
| `KERNEL_FINGERPRINT` | `/proc/version` |
| `ROOTFS_FINGERPRINT` | the first readable file of `ROOTFS_FILES` that contains it |
| `ROOTFS_FILES` | default `/etc/os-release /usr/lib/os-release /etc/issue /etc/build /etc/version` |
| `FIRMWARE_FINGERPRINT` | `/sys/class/dmi/id/bios_version` (SMBIOS), explicit only |

The firmware ID never defaults to `FINGERPRINT`: the boot firmware is not
built by the image build, so it does not carry the image build ID. A firmware
that publishes no SMBIOS table cannot be checked from Linux, so that one check
is recorded as SKIP with the reason, and the firmware banner on the boot
console is the place to check it.

## Identity printed for attribution

The console shows `/proc/version`, os-release, the SMBIOS vendor, version,
date and board, and one summary line:

```
BOOT-IMAGE-IDENTITY kernel=<release> kernel_source=<sha> os_id=<id> os_version=<version> bios_version=<version>
```

`kernel_source` is the `-g<sha12>` suffix meta-qcom adds to the kernel release
(`recipes-kernel/linux/linux-qcom-localversion.inc`); kernels from other
builds may have none. The rootfs version on meta-qcom-distro images is
`DISTRO_VERSION = "2.99+snapshot-${METADATA_REVISION}"`
(`conf/distro/include/qcom-base.inc`).

## Image applicability

| Image | Applies | Source |
| --- | --- | --- |
| Yocto base and overlay | yes | kernel module tree and os-release are part of every image |
| Debian, Ubuntu, CentOS Stream | yes | the qcom-next kernel package installs `/lib/modules/<release>`; os-release is mandatory there |

## Usage

```
./run.sh [--fingerprint ID] [--kernel-fingerprint ID] [--rootfs-fingerprint ID]
         [--rootfs-files "PATHS"] [--firmware-fingerprint ID]
```

Evidence is kept under `results/Boot_Image_Fingerprint_Validation/run-*` and
everything needed to debug is printed to the console. The result is
`Boot_Image_Fingerprint_Validation.res`.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
