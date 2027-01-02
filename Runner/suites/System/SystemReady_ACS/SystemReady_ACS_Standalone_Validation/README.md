# SystemReady_ACS_Standalone_Validation

Validate each check of the ACS Linux tools: capsule update, PSCI, SMBIOS, block-device read/write, ethtool, network boot, runtime device mapping and FF-A. Reads `capsule_update.json`, `psci.json`, `smbios_check.json`, `read_write_check_blk_devices.json`, `ethtool_test.json`, `network_boot.json`, `runtime_dev_map.json` and `ffa.json` from the `acs_results/acs_summary/acs_jsons` directory
the Arm SystemReady ACS log parser writes, and reports one testcase per test
with the ACS verdict and its reasons.

The suite runs only in the Linux of the Arm SystemReady DT ACS live image,
flashed with the board's firmware, after `ACS automated test suites run is
completed`. See [the SystemReady_ACS README](../README.md) for results
discovery, the verdict rules and the LAVA job shape. It is not part of any
other plan. Elsewhere it FAILs, because there are no ACS results.

| Option | Default | Purpose |
| --- | --- | --- |
| `--results` | discovered | acs_results directory. By default `/mnt/acs_results_template/acs_results`, then `/mnt/acs_results`, then the BOOT_ACS partition, mounted read-only and unmounted on exit |

```sh
./run.sh
./run.sh --results /path/to/acs_results
```

- When the ACS band does not run a component, that component is SKIP. The
  reason quotes the `merged_results.json` entry, or says the entry is absent.
- When the ACS reports a verdict for a component but its JSON is missing,
  that component is FAIL.
- `SystemReady_ACS_Standalone_Validation.res` holds the suite verdict.
- `SystemReady_ACS_Standalone_Validation_cases.res` holds one line per testcase.
- The parser output, the summary and the provenance are kept under
  `results/SystemReady_ACS_Standalone_Validation/run-*`.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
