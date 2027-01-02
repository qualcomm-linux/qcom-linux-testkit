# SystemReady_ACS suites

These suites report the results of an Arm SystemReady devicetree band ACS run
([arm-systemready](https://github.com/ARM-software/arm-systemready)) as
testcases. One suite covers one ACS suite. Each reports one testcase for every
test in the JSON that the ACS log parser wrote, with the ACS verdict and its
reasons.

## Where they run

The suites run only in the Linux of the Arm SystemReady DT ACS live image,
flashed together with the board's firmware. They run after the ACS prints
`ACS automated test suites run is completed`. The ACS runs its UEFI suites
(SCT, BSA, PFDI) and its Linux suites (FWTS, BSA, dt-validate and the Linux
tools) unattended across several reboots. It stores every log on its BOOT_ACS
partition and parses the logs into `acs_results/acs_summary/acs_jsons`. The
suites read only those JSON files, so each verdict is the ACS's own verdict.

These suites are not part of the meta-qcom, nightly or PR validation plans,
because the ACS boots an image of its own, not the image under test. Their own
plan is [`Runner/plans/systemready-acs.yaml`](../../../plans/systemready-acs.yaml).
On any other image they FAIL, because there are no ACS results (`run-test.sh all`
included).

The results are bound to the run under test by three things: the board is
freshly flashed with the ACS bundle, the Compliance suite checks that the ACS
finished (`acs-completed`), and the SMBIOS BIOS version must carry the
firmware's build fingerprint (`--firmware-fingerprint`).

## Results discovery

1. `--results <dir>` when given. The directory must exist.
2. Otherwise `/mnt/acs_results_template/acs_results`, then `/mnt/acs_results`,
   where the ACS init scripts leave them.
3. Otherwise `acs_results_template/acs_results` or `acs_results` on the
   partition labelled `BOOT_ACS` (`blkid -L`, else `findfs LABEL=`). If the
   partition is not mounted yet, the suite mounts it read-only below its
   evidence directory and unmounts it on exit.

If no location holds results, the suite FAILs and lists every location it
checked. A results tree without `acs_summary/acs_jsons/merged_results.json`
FAILs with "ACS did not finish".

## Suites

| Suite | ACS JSON | What it proves |
| --- | --- | --- |
| [SystemReady_ACS_Compliance_Validation](SystemReady_ACS_Compliance_Validation/README.md) | `merged_results.json` | The ACS finished on this firmware. Gives the ACS compliance verdict per mandatory, conditional, recommended and extension suite, and overall |
| [SystemReady_ACS_SCT_Validation](SystemReady_ACS_SCT_Validation/README.md) | `sct.json` | Each UEFI SCT test of the EBBR sequence: the firmware's UEFI boot and runtime services |
| [SystemReady_ACS_BSA_Validation](SystemReady_ACS_BSA_Validation/README.md) | `bsa.json` | Each Arm BSA rule run from UEFI and Linux: PE, GIC, timers, watchdog, PCIe, SMMU, memory map |
| [SystemReady_ACS_FWTS_Validation](SystemReady_ACS_FWTS_Validation/README.md) | `fwts.json` | Each FWTS test: UEFI runtime services, variables, DT and SMBIOS tables as the OS sees them |
| [SystemReady_ACS_DT_Validation](SystemReady_ACS_DT_Validation/README.md) | `dt_validate.json`, `dt_kselftest.json`, `dtb_alignment.json`, `reserved_memory_map.json`, `spin_table_check.json` | The firmware's devicetree against the DT schemas and the kernel's DT selftest, plus the DTB, reserved-memory and CPU enable-method checks |
| [SystemReady_ACS_Standalone_Validation](SystemReady_ACS_Standalone_Validation/README.md) | `capsule_update.json`, `psci.json`, `smbios_check.json`, `read_write_check_blk_devices.json`, `ethtool_test.json`, `network_boot.json`, `runtime_dev_map.json`, `ffa.json` | Each check of the ACS Linux tools: capsule update, PSCI, SMBIOS, block-device read/write, ethtool, network boot, runtime device mapping and FF-A |
| [SystemReady_ACS_PFDI_Validation](SystemReady_ACS_PFDI_Validation/README.md) | `pfdi.json` | Each PFDI rule: the firmware's platform fault detection interface |
| [SystemReady_ACS_PostScript_Validation](SystemReady_ACS_PostScript_Validation/README.md) | `post_script.json` | Each check of the systemready-scripts post-run analysis of the logs |

## Verdicts

- **Testcases.** The ACS result strings map to testcase verdicts as follows:
  - `PASSED`, `PASSED(*PARTIAL)` and `WARNING` are PASS. A warning stays
    visible in the detail.
  - `FAILED` and `ABORTED` are FAIL.
  - A failure the ACS waiver file waived (`FAILED (WITH WAIVER)`) is PASS, and
    the detail shows the waiver. This is the same rule the ACS applies to
    compliance.
  - `SKIPPED`, `IGNORED`, `KNOWN ... LIMITATION`, `NOT TESTED (...)` and
    `... NOT SUPPORTED` are SKIP, with the ACS string as the reason.
  - `UNKNOWN`, or a verdict the parser does not know, is FAIL.
  - Counter blocks are FAIL when a failure or abort is counted, PASS when a
    pass or warning is counted, and SKIP when only skips are counted.
- **A suite the ACS band does not run.** The JSON is absent and
  `merged_results.json` either has no compliance entry for the suite, or
  reports `Not Run` for a suite that is not mandatory. This is SKIP, and the
  reason quotes the ACS entry or says it is absent.
- **A suite the ACS ran but whose results are missing.** The JSON is absent
  although `merged_results.json` reports a verdict for the suite, including
  `Not Compliant: not run`. This is FAIL.
- **Malformed input.** A JSON that is not valid, is larger than 64 MiB, has
  duplicate keys or does not follow the ACS schema is FAIL. So is a JSON
  that holds no tests.
- **Overall.** A suite is FAIL when any testcase FAILs. Otherwise it is PASS
  when any testcase passes, and SKIP when nothing ran.

Every suite prints the provenance of the results: the band, date, ACS version,
system name, firmware and UEFI versions, and the SHA256 of each JSON. It then
prints its counts and every failing case with the ACS reasons, followed by one
line per testcase.

## Result files

- `<suite>.res`: the suite verdict.
- `<suite>_cases.res`: one `<case> <verdict>` line per testcase.

The YAML publishes both with `send-to-lava.sh`. The parser output, the
summary, a copy of `merged_results.json` and `provenance.json` are kept under
`results/<suite>/run-*` in the working directory.

## Archive dump

`SystemReady_ACS_Compliance_Validation --dump 1` prints the results as a gzip
tarball, base64 encoded, between these two lines:

```
SYSTEMREADY-ACS-ARCHIVE-BEGIN acs_results.tar.gz <bytes> <sha256>
SYSTEMREADY-ACS-ARCHIVE-END
```

The tarball leaves out the `linux_dump/firmware` copy of `/sys/firmware`. To
rebuild it on a host from the console log:

```sh
awk '/^SYSTEMREADY-ACS-ARCHIVE-BEGIN/{p=1;next} /^SYSTEMREADY-ACS-ARCHIVE-END/{p=0} p' job.log |
    tr -d '\r' | base64 -d > acs_results.tar.gz
sha256sum acs_results.tar.gz
```

## LAVA job shape

The suites need a dedicated LAVA job per board that flashes the ACS bundle.
The bundle is the Arm SystemReady DT ACS live image plus that board's boot
firmware, as a qcomflash tarball. The reference is the open-boot-stack
SystemReady DT ACS job on qcs6490-rb3gen2 (lava.infra.foundries.io job 471091,
about 1 h 40 min). A smoke variant trims the SCT sequence to check the
pipeline in about an hour.

1. `deploy: to: qdl` of the ACS bundle, with the Testkit tree in the LAVA
   overlay (`overlays: lava: true` on the bundle's `rootfs.img`).
2. `boot: method: qdl`, then `boot: method: minimal`.
3. Test monitors that match the firmware fingerprint in the boot banners on
   the cold boot, and on every boot of the ACS's unattended reboot sequence,
   until `Please wait acs results are syncing on storage medium`.
4. `boot: method: minimal, reset: false` with `auto_login` at the prompt
   `ACS automated test suites run is completed`, user `root` and prompt
   `root@genericarm64:~#`.
5. One test definition per suite, in the order of the plan, with
   `FIRMWARE_FINGERPRINT` and `DUMP: "1"` for the Compliance suite.
6. An interactive `poweroff`.

## Standalone use

On a target booted into the ACS Linux, after the automated run:

```sh
cd Runner/suites/System/SystemReady_ACS/SystemReady_ACS_SCT_Validation
./run.sh
./run.sh --results /path/to/acs_results
```

The suites need `python3` and `awk`, which the ACS Linux ships for its own
log parser. The archive dump also needs `tar`, `gzip`, `base64` and
`sha256sum`. They install nothing.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
