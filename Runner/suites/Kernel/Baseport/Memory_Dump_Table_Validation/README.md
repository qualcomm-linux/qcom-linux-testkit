Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# Memory_Dump_Table_Validation

Validates the Memory Dump V2 set-up without crashing the target:
`drivers/firmware/qcom/memory_dump_v2.c` and `memory_dump_dev.c`, which the
debug distribution enables through `qcom_debug.config`.

The test reports SKIP when the kernel does not enable
`CONFIG_QCOM_MEMORY_DUMP_V2` and `CONFIG_QCOM_MEMORY_DUMP_DEV`, which is the
case for non-debug builds (FAIL with `--required 1`). Otherwise it requires:

- the `msm_mem_dump` platform device, which `memory_dump_dev` registers for
  SoCs listed in its dump tables, bound to the `msm_mem_dump` driver;
- no dump table set-up failure in the kernel log; the `MSM Memory Dump ...
  table set up` message is reported when it is still in the log;
- crash dumps enabled (`download_mode` full or mini), so the registered
  regions are collected after a crash. `download_mode=off` is set by the
  boot command line or another tool, so it is a SKIP subresult that names
  `qcom_scm.download_mode=1`, not a FAIL of the table.

When the SoC's dump table includes the CPUSS register dump, the test also
checks its configuration interface on `msm_mem_dump`:

- `format_version` is 1 or 2. The driver zeroes the table at probe and
  writes its header only on `register_reset` or a `core_reg_num` change, so
  on a fresh boot it reads `format_version` 0 and `core_reg_num` 0. In that
  state the test initializes the table with `register_reset` and expects
  format version 2 and `core_reg_num` 1. The table then holds the driver
  default (no entries) until the next boot;
- `register_config` rejects malformed entries (unaligned offset, zero
  length, invalid per-core flag, unknown command, oversized delay);
- it accepts a delay entry (`0 1 d`), which has no register address, and lists
  it under the system registers;
- `core_reg_num` cannot change while entries exist;
- `register_reset` rejects 0, and 1 empties the list and unlocks
  `core_reg_num`.

These checks need root and an unconfigured list; otherwise they are skipped
and the list is left unchanged. A failure found before that point still
makes the result FAIL. The test resets the list when it changed it.

There is no separate interface for enabling or disabling CPU dumps at
runtime: crash dump collection is controlled by `download_mode`
(`Download_Mode_Control_Validation`) and the CPUSS register content by this
list. `Memory_Dump_Crash_Capture` triggers a real crash dump.

## Usage

```sh
./run.sh
./run.sh --required 1
```

| Option | Default | Meaning |
|---|---|---|
| `--required` | `0` | `1` fails when Memory Dump V2 is not enabled |

Evidence is written to `./results/Memory_Dump_Table_Validation/run-*` and the
result to `./Memory_Dump_Table_Validation.res`.
