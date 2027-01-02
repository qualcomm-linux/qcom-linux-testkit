# SDCard_Boot_Validation

**DESTRUCTIVE.** Wipes and reflashes the SD card and reboots the target.

Phased reset suite for PR78573 (boot QLI from an SD card):

1. `--phase arm`: find the SD card (mmc host, card type SD; never the boot/root disk),
   resolve the payload (`SD_IMAGE_DIR` or `SD_IMAGE_URL` tar archive with `efi.bin|esp.img`,
   `boot.img`, `rootfs.img|rootfs.ext4`), wipe, create a GPT layout (ESP, boot, rootfs) with
   `sfdisk`, `mkfs.vfat`/`mkfs.ext4` each partition, `dd` the images, compare the sha256
   of every partition against its image, record the PARTUUIDs and stage the state into the
   SD rootfs (`STATE_DIR` and `/etc/SDCard_Boot_Validation`), because the next boot
   runs from the SD card and cannot see the old root.
2. `--phase trigger`: reboot (last YAML step).
3. The job boots from the SD card (boot-source selection or `hard_reset`).
4. `--phase verify`: new boot_id, root device PARTUUID equals the recorded rootfs PARTUUID,
   root disk is an SD card, `root=` matches, ESP mounted from the recorded PARTUUID (SKIP
   when the image does not mount it), `is-system-running` = `running`, no mmc/ext4/vfat fault.

`--phase auto` (YAML default) verifies when a reboot is pending and arms otherwise.

## Standalone usage

```sh
./run.sh --phase arm --image-dir /data/sdimage
./run.sh --phase trigger
# boot from the SD card, then
./run.sh --phase verify
```

Options: `--state-dir`, `--sd-device`, `--image-dir`, `--layout-file`, `--esp-mib`, `--boot-mib`,
`--reboot-delay`, `--system-timeout`, `--result-name`. A `layout.sfdisk` in the payload overrides the
default layout (it must define three partitions, ESP, boot, rootfs, in this order).

PASS: card prepared (or booted from it, verify). FAIL: partition/format/copy error, checksum
mismatch, verify boot whose root is not the SD card. SKIP: not root, tool absent, no SD card,
only the boot disk is an SD card, payload absent, no armed state.

LAVA: the YAML declares `testkit: {reboot: {mode: warm}}`, so the PR controller runs the arm phase,
waits for the login after the self-reboot and runs the verify phase of the same definition. Dispatch
with fresh_boot on units whose SD card has boot priority. `--phase trigger` reboots only for an arm of
the current boot, so a failed verify on the SD boot does not reboot again. Related suites:
`SDCard_Boot_Detect_Validation`, `SDCard_Boot_Payload_Validation`.
Open gaps: concurrency (single owner device), stability (repeat flashing wears the card) and KPI
(flash/boot time) are not implemented here.

## Image applicability

| Image | Expectation |
|-------|-------------|
| base (qcom-console-image / meta-qcom-distro) | runs; mmc/sdhci-msm, ext4, vfat in the kernel; util-linux provides sfdisk and blkid, e2fsprogs mkfs.ext4, dosfstools mkfs.vfat |
| overlay (Config 2) | same, nothing overlay specific |
| debug | not required |

A missing tool is a SKIP naming the tool (not on the image by packaging); a card that is
detected but unusable FAILs.
