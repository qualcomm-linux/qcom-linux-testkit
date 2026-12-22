Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# DCC Config Interface

Validates input checking and list management in the Qualcomm DCC debugfs
interface (`/sys/kernel/debug/qcom_dcc`, discovered at runtime). No register is read through DCC unless an address is known to be
safe.

Checks:

- Enabling an empty link list is rejected.
- These instructions are rejected and leave no partial configuration:
  - a zero length
  - a length larger than the SRAM
  - an unknown bus
  - an unknown instruction type
  - a loop instruction with more than ten tokens
- A trigger value other than `1` is rejected.
- With a known address: the GCC GPLL0 mode register at the base of the
  enabled `qcom,*-gcc` device-tree node, or `--address`, as `R <addr> 1 ahb`,
  reads back as `R 0x<addr> 0x1 ahb`, the list enables, a second enable is rejected
  and the list disables. These checks are skipped when a rejection check
  was accepted; the accepted instructions are then cleared with
  `config_reset` and the saved lists are restored first.
- After disabling every list, `config_reset` clears every list.
- The saved configuration of every list is restored and verified, and the
  kernel log has no DCC errors, oopses or `BUG:` lines.

```sh
cd Runner
./run-test.sh DCC-Config-Interface
./run.sh --list auto|N --address 0xADDR
```

## Prerequisites

- `CONFIG_QCOM_DCC` and `CONFIG_QCOM_DCC_DEV`, which are only set by
  `qcom_debug.config` on `DEBUG_BUILD` images: the meta-qcom `debug` image
  profile, published by its Extended Build. Other images, catchall included,
  report `SKIP`.
- debugfs, mounted by the test when needed.
- A SoC with a DCC configuration in `qcom-dcc-dev`.

## Results

- `PASS`: every rejection, acceptance, reset and restore check held.
- `FAIL`: a malformed instruction was accepted, a valid one was not, reset
  left configuration behind, or restoration failed.
- `SKIP`: DCC is not built, the SoC has no DCC configuration, or no link list
  is free. The accepted-instruction checks are skipped when no safe address
  is known (no `qcom,*-gcc` node and no `--address`)
  or a rejection check failed, and the enable checks are skipped
  when the enabled default lists leave no SRAM room for the test list. When
  the accepted-instruction or enable checks did not run for a missing
  address or a full SRAM, the result is `SKIP`, or `FAIL` when another check
  failed, never `PASS`.

Evidence is written under `results/DCC-Config-Interface/`.
