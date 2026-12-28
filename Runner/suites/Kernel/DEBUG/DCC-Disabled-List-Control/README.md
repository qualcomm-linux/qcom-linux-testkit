Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# DCC Disabled List Control

Negative control for the Qualcomm DCC software trigger. The driver
(`drivers/misc/qcom-dcc.c`) runs only lists set in `enable_bitmap` in
`dcc_sw_trigger()` and writes the SRAM only in `dcc_enable()`. A programmed
list that was never enabled must therefore capture nothing.

Debug build only (`qcom_debug.config`, meta-qcom `DEBUG_BUILD=1`, LAVA distro
debug). Other images report `SKIP` because CONFIG_QCOM_DCC is absent.

Steps:

1. Locate DCC, snapshot every list, disable the kernel default lists, write
   `config_reset`.
2. Program a free list with a safe read (the GCC GPLL0 mode register, or
   `--address`), check the readback, and check it still reads disabled and the
   SRAM did not change.
3. Fire `--triggers` software triggers. Each must succeed and the SRAM must be
   identical to the dump before. Any changed word is a `FAIL` (data captured for
   a disabled list).
4. Enable the same list and fire a trigger. At least `--words` fill words must
   be replaced, otherwise the control proves nothing and `FAIL`s.
5. Disable the list, trigger again: the SRAM must stay as captured.
6. Restore the saved lists and scan the kernel log for DCC faults.

## Standalone usage

```sh
cd Runner/suites/Kernel/DEBUG/DCC-Disabled-List-Control
./run.sh [--list auto|N] [--address 0xADDR] [--words N] [--triggers N]
```

Run as root on a debug image. The same verdict is produced under LAVA with the
YAML params `LIST`, `ADDRESS`, `WORDS`, `TRIGGERS` (default 5).

## Results

- `PASS`: disabled list captured nothing, enabled list captured, lists restored.
- `FAIL`: SRAM changed with the list disabled, trigger or enable failed, the
  enabled capture was empty, restore failed, or the kernel logged DCC errors.
- `SKIP`: DCC absent on this image or SoC, no free list, no GCC node and no
  `--address`, the list is locked by another owner, or the SRAM has no room.

Evidence is under `results/DCC-Disabled-List-Control/` and the SRAM dumps and
changed words are printed on the console.

Other DCC levels are covered by the existing DCC-Concurrent-Capture,
DCC-Software-Trigger-Stability and DCC-Trigger-Latency-KPI suites.
