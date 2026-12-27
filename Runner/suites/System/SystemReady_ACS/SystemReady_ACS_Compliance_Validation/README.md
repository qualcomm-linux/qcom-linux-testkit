# SystemReady_ACS_Compliance_Validation

Check that the Arm SystemReady ACS automated run finished on the firmware
under test, and report the ACS compliance verdict for each suite and overall,
from `merged_results.json`.

The suite runs only in the Linux of the Arm SystemReady DT ACS live image,
flashed with the board's firmware, after `ACS automated test suites run is
completed`. See [the SystemReady_ACS README](../README.md) for results
discovery, the verdict rules and the LAVA job shape. Elsewhere it FAILs,
because there are no ACS results.

## Testcases

| Testcase | Verdict |
| --- | --- |
| `archive-dump` | With `--dump 1`: PASS when the results were printed between the `SYSTEMREADY-ACS-ARCHIVE` markers. This runs even when the ACS did not finish, so the console keeps the partial logs |
| `acs-completed` | PASS when `acs_summary/acs_jsons/merged_results.json` exists. Otherwise FAIL, listing the locations checked or saying that the ACS did not finish |
| `firmware-fingerprint-dmi` | With `--firmware-fingerprint`: PASS when `/sys/class/dmi/id/bios_version` contains the fingerprint, FAIL otherwise. This binds the results to the firmware under test |
| `<requirement>-<suite>` | The ACS verdict for each suite in `merged_results.json`, for example `mandatory-sct` or `recommended-bsa` (see below) |
| `extension-bbsr`, `extension-scmi` | The ACS BBSR and SCMI results, when the summary has them. The ACS keeps them out of the overall result |
| `overall-compliance` | The ACS overall compliance result |

The suite verdicts map as follows:

- `Compliant` is PASS.
- `Compliant with waivers` is PASS with a visible warning.
- `Not Compliant` is FAIL, including `Not Compliant: not run`.
- `Not Run` is SKIP for a conditional, recommended or extension suite. It is
  FAIL for a mandatory suite or one named in `--required-suites`.

The verdicts follow `common/log_parser/merge_jsons.py` of arm-systemready.

## Options

| Option | Default | Purpose |
| --- | --- | --- |
| `--results` | discovered | acs_results directory. By default the fixed ACS locations, then the BOOT_ACS partition, mounted read-only and unmounted on exit |
| `--required-suites` | unset | Comma-separated ACS suites that must have run, for example `SCT,FWTS,BSA`. A band prefix such as `EBBR-` is optional |
| `--summary-sha256` | unset | Expected `merged_results.json` SHA256 from the producing job, for results imported from elsewhere |
| `--firmware-fingerprint` | unset | Build fingerprint that the SMBIOS BIOS version must contain |
| `--dump` | `0` | `1` prints the results archive to the console |

```sh
./run.sh --firmware-fingerprint RB3G2FP-261005-174956-sr --dump 1
./run.sh --results /path/to/acs_results --required-suites SCT,FWTS --summary-sha256 <sha256>
```

- `SystemReady_ACS_Compliance_Validation.res` holds the suite verdict.
- `SystemReady_ACS_Compliance_Validation_cases.res` holds one line per
  testcase.
- `results/SystemReady_ACS_Compliance_Validation/run-*` keeps the parser
  output, the summary, a copy of `merged_results.json`, the provenance (band,
  date, ACS and firmware versions, SHA256) and the archive.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
