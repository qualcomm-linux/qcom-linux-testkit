Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# Memory_Dump_CPUSS_Register_Config_Validation

Level: Functional (error and boundary paths). Debug build validation of the Memory Dump V2 CPUSS dump table
(`drivers/firmware/qcom/memory_dump_v2.c`, `msm_mem_dump`).

Exercises the CPUSS register dump ABI: `core_reg_num`, `register_config`,
`register_reset`, `format_version`.

Cases: defaults; the commands r (word and longer), default command, w, R, d on
the system list; a per-core register listed first; EINVAL for a second per-core
register at `core_reg_num` 1; EPERM when `core_reg_num` changes while registers
exist; 11 rejected requests (alignment, zero length, unknown command, per-core
flag, bad number, repeat and delay limits, region overflow) that leave the list
unchanged; `register_reset` accepting only 1; hexadecimal `core_reg_num`;
per-core capacity of `core_reg_num` 3; the `core_reg_num` capacity bound found by
doubling and the values 0x7fffffff, 0x80000000, 0xffffffff and 0x100000000,
which must be rejected (the driver computes `5 + 2 * core_reg_num` in 32 bits,
so a wrapped value can pass the bound check); the system register region
bound; a read of 8 bytes at offset 0, which the listing must show (a first word
of 0 is also the empty-slot marker of `register_config_show`).

Parameters: `REQUIRED`, `FILL_LIMIT` (0 = twice the per-core capacity, at most 16384).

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

Usage: `./run.sh --help`, or the `Memory_Dump_CPUSS_Register_Config_Validation.yaml` LAVA definition.
