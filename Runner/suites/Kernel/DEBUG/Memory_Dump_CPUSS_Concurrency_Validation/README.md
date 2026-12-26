Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# Memory_Dump_CPUSS_Concurrency_Validation

Level: Concurrency. Debug build validation of the Memory Dump V2 CPUSS dump table
(`drivers/firmware/qcom/memory_dump_v2.c`, `msm_mem_dump`).

Starts `WORKERS` clients together behind a gate and waits for each PID:

1. SPR writers on separate CPU regions (one per worker; needs 2 regions);
2. SPR writers on one shared region: no lost or duplicated entry, each
   writer's order kept (the driver's mutex serialises them);
3. system register writers on the shared register list;
4. mixed: SPR and register writers with two readers that validate every capture
   of `spr_config`, `sprs_format_version`, `register_config`, `core_reg_num` and
   `format_version`, under CPU burner load (`LOAD` 1).

Per-client accepted and rejected counts are printed on the console. Any
rejection, malformed read, missing or foreign entry, or kernel fault is a FAIL.

Parameters: `REQUIRED`, `WORKERS` (4), `OPS` (25), `LOAD` (1), `TIMEOUT` (120).

## Requirements

- Root, `CONFIG_QCOM_MEMORY_DUMP_V2` and `CONFIG_QCOM_MEMORY_DUMP_DEV`, and a
  bound `msm_mem_dump` device (`MEMDUMP_DEVICE` overrides its sysfs path).
- Debug build validation only: the debug distribution enables the driver
  through `qcom_debug.config`. Run with `distro=debug`.
- SKIP when the kernel has no Memory Dump V2, when the SoC's dump table has no
  matching region (`spr_config` for per-CPU SPR dumps, `register_config` for
  CPUSS_REGDUMP 0xEF), or when the list under test is already configured (it
  is then left untouched). `--required 1` turns "not enabled in this kernel"
  into FAIL. An incomplete attribute set is a FAIL.
- Every run empties the SPR lists and resets the CPUSS register list it used.

Usage: `./run.sh --help`, or the `Memory_Dump_CPUSS_Concurrency_Validation.yaml` LAVA definition.
