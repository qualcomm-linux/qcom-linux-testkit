# SystemReady_ACS_DT_Validation

Validate the firmware's devicetree: dt-validate against the DT schemas, the kernel DT selftest, DTB alignment, the reserved memory map and the CPU enable method. Reads `dt_validate.json`, `dt_kselftest.json`, `dtb_alignment.json`, `reserved_memory_map.json` and `spin_table_check.json` from the `acs_results/acs_summary/acs_jsons` directory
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
- `SystemReady_ACS_DT_Validation.res` holds the suite verdict.
- `SystemReady_ACS_DT_Validation_cases.res` holds one line per testcase.
- The parser output, the summary and the provenance are kept under
  `results/SystemReady_ACS_DT_Validation/run-*`.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
