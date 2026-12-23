Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# Memory_Dump_CPUSS_Config_KPI

Level: KPI. Debug build validation of the Memory Dump V2 CPUSS dump table
(`drivers/firmware/qcom/memory_dump_v2.c`, `msm_mem_dump`).

Measures, on an idle system, `spr_config` and `register_config` write time,
listing read time with `BATCH` entries, and `sprs_register_reset` and
`register_reset` time, in microseconds per operation. A discarded warm-up, then
`SAMPLES` samples of `BATCH` operations; min, median and max are written to
`results/<run>/kpi-results.txt` and the log with the shell loop baseline (the
same loop writing a regular file). Goals (`MAX_*_US`, 0 = off) are optional and
compared with the median. PASS when every metric was measured with valid data.

Parameters: `REQUIRED`, `SAMPLES` (7), `BATCH` (50), `WARMUP` (1),
`MAX_SPR_WRITE_US`, `MAX_REG_WRITE_US`, `MAX_READ_US`, `MAX_RESET_US`.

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

Usage: `./run.sh --help`, or the `Memory_Dump_CPUSS_Config_KPI.yaml` LAVA definition.
