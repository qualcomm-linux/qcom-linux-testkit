# SDCard_Boot_Detect_Validation

Read-only. Detects the SD card, proves it is not the boot/root disk, checks that the sysfs
size agrees with `blockdev --getsize64` and that two cache-flushed reads of the first
`READ_MIB` MiB are identical and non-empty.

## Standalone usage

```sh
./run.sh [--sd-device mmcblk1] [--read-mib 4]
```

SKIP: no SD card, only the boot disk is an SD card, tool missing.

## Image applicability

| Image | Expectation |
|-------|-------------|
| base (qcom-console-image / meta-qcom-distro) | runs; mmc/sdhci-msm, ext4, vfat in the kernel; util-linux provides sfdisk and blkid, e2fsprogs mkfs.ext4, dosfstools mkfs.vfat |
| overlay (Config 2) | same, nothing overlay specific |
| debug | not required |

A missing tool is a SKIP naming the tool (not on the image by packaging); a card that is
detected but unusable FAILs.
