Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# Memory_Dump_CPUSS_Table_Validation

Level: Functional (L0 + table consistency). Debug build validation of the Memory Dump V2 CPUSS dump table
(`drivers/firmware/qcom/memory_dump_v2.c`, `msm_mem_dump`).

Checks the dump table that `memory_dump_dev` hands to `memory_dump_v2.c`, as
visible through `msm_mem_dump`:

1. no table construction error in the kernel log;
2. each SPR region belongs to a distinct possible CPU below the driver's
   `MAX_CORE_NUM` and every possible and online CPU has one
   (`--expect-all-cpus 0` relaxes this);
3. format versions: SPR regions 1, the CPUSS register region 2;
4. region wiring: CPU n receives n+1 entries and each region lists exactly its
   own;
5. every region has the same capacity (ENOMEM after the same number of SPRs)
   and filling one region leaves another untouched.

Parameters: `REQUIRED`, `FILL_LIMIT` (4096), `EXPECT_ALL_CPUS` (1).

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

Usage: `./run.sh --help`, or the `Memory_Dump_CPUSS_Table_Validation.yaml` LAVA definition.
