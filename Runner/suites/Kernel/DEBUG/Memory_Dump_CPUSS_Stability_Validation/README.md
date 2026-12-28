Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# Memory_Dump_CPUSS_Stability_Validation

Level: Stability. Debug build validation of the Memory Dump V2 CPUSS dump table
(`drivers/firmware/qcom/memory_dump_v2.c`, `msm_mem_dump`).

Repeats a configure, verify and reset iteration for `ITERATIONS` or `DURATION`
seconds. Each iteration adds 1-3 SPRs per CPU region, checks the exact listing,
rejects an out-of-range CPU, resets and checks emptiness; and sets
`core_reg_num` 1-4, fills the per-core registers, adds system registers of every
command, checks the listing, rejects a surplus per-core and an unaligned
register, resets and checks the defaults. Every `HEALTH_EVERY` iterations the
driver binding and this test's open files are checked; at the end kernel-held
memory growth (limit `MAX_KERNEL_GROWTH_KB`), task count, kmemleak (when the
debug kernel provides it) and the kernel log. The first failing iteration is
reported.

Parameters: `REQUIRED`, `ITERATIONS` (100), `DURATION` (0), `HEALTH_EVERY` (10),
`MAX_KERNEL_GROWTH_KB` (4096), `MAX_FD_GROWTH` (8).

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

Usage: `./run.sh --help`, or the `Memory_Dump_CPUSS_Stability_Validation.yaml` LAVA definition.
