# SDCard_Boot_Payload_Validation

Read-only pre-flight of the payload given by `SD_IMAGE_DIR` / `SD_IMAGE_URL`: images exist and
are non-empty, the ESP has a FAT boot sector, `SHA256SUMS` (optional) verifies, the images fit
the default layout and the SD card, when one is present.

## Standalone usage

```sh
./run.sh --image-dir /data/sdimage [--esp-mib 256] [--boot-mib 1024]
```

SKIP: no payload supplied.

## Image applicability

| Image | Expectation |
|-------|-------------|
| base (qcom-console-image / meta-qcom-distro) | runs; mmc/sdhci-msm, ext4, vfat in the kernel; util-linux provides sfdisk and blkid, e2fsprogs mkfs.ext4, dosfstools mkfs.vfat |
| overlay (Config 2) | same, nothing overlay specific |
| debug | not required |

A missing tool is a SKIP naming the tool (not on the image by packaging); a card that is
detected but unusable FAILs.
