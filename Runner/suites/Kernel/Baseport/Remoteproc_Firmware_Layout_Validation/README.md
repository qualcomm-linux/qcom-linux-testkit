Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# Remoteproc_Firmware_Layout_Validation

Validates where remote processor firmware is loaded. Qualcomm firmware images
are ELF files in MDT or MBN form. The kernel MDT loader (`qcom_mdt_load()` and
`qcom_mdt_load_no_init()`) copies their segments into the reserved-memory
carveout named by the processor's `memory-region`:

- a **relocatable** image (a loadable segment has `QCOM_MDT_RELOCATABLE`,
  `p_flags` bit 27) is moved so its lowest `p_paddr` lands at the carveout
  start. For PAS processors, TrustZone is told the new base with
  `qcom_scm_pas_mem_setup()`;
- a **fixed** image is loaded at its own `p_paddr`, which must lie inside the
  carveout.

For each processor bound to `qcom_q6v5_pas`, `qcom_q6v5_adsp`, `qcom-wcnss-pil`
or `qcom-q6v5-wcss-pil`, the test reads the firmware named by the sysfs
`firmware` attribute from the image firmware paths. For PAS processors with a
DTB image, it also reads the second `firmware-name`. It then:

1. resolves the matching `memory-region` entry to its reserved-memory node and
   decodes its `reg`;
2. validates the ELF header as `mdt_header_valid()` does;
3. requires every loadable segment (`PT_LOAD`, nonzero `p_memsz`, not the hash
   segment) to fit the carveout at the address the loader would use, with
   `p_filesz` no larger than `p_memsz`;
4. for PAS and WCNSS images, requires the ELF header and hash segment that
   `qcom_mdt_read_metadata()` passes to TrustZone for authentication;
5. for split images (`.mdt`), requires each `.bNN` segment file with the
   segment's `p_filesz` bytes;
6. requires the kernel log to show no loader rejection for the device.

A processor in the `running` state shows its image was authenticated and
booted from the carveout. An `offline` processor is checked but its boot is
not shown. `attached` processors were started before Linux and are not
checked, nor are drivers with their own loader, such as `qcom-q6v5-mss`.

The test is read-only. `.xz` and `.zst` images need `xz` or `zstd` in the image.
An image that cannot be found or read is listed in `unverified.txt` and does
not fail the test.

## Usage

```sh
./run.sh
./run.sh --processors adsp,cdsp
```

| Parameter | Default | CLI option |
|---|---|---|
| `PROCESSORS` | `null` (every processor) | `--processors` |

## Result

- PASS: every checked image fits its carveout and passes the loader checks.
  Each processor gets one result that names its images and carveouts, and
  one INFO line per image gives its segment count, link and load addresses
  and carveout.
- FAIL: an image cannot be loaded as described, a `memory-region` does not
  resolve, or the kernel log shows a loader rejection. The matching loader
  lines are replayed to the console.
- SKIP: no remote processor, no runtime device tree, or no carveout-loaded
  image that could be read.

Evidence is kept under `./results/Remoteproc_Firmware_Layout_Validation/run-*`:
program headers and layout per image, the phandle index, the boot log,
`checked.txt` and `unverified.txt`.
