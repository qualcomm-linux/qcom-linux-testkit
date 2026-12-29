Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# Memory_Dump_CPUSS_Hotplug_Validation

Level: Functional (lifecycle: CPU hotplug). Debug build validation of the Memory Dump V2 CPUSS dump table
(`drivers/firmware/qcom/memory_dump_v2.c`, `msm_mem_dump`).

For up to `MAX_CPUS` hotplug-capable CPUs with a dump region, `CYCLES` times:
save the SPR lists, region versions and CPUSS register list, offline the CPU,
require the dump table unchanged, require the offline CPU's SPR region to stay
configurable (a crash dump of that CPU after it comes back needs it), online
the CPU and require every list and version to match what was configured. Every
CPU taken offline is restored in cleanup.

SKIP when no CPU has a writable online control and a region, or a CPU cannot be
offlined (EBUSY after retries).

Parameters: `REQUIRED`, `MAX_CPUS` (2), `CYCLES` (2).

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

Usage: `./run.sh --help`, or the `Memory_Dump_CPUSS_Hotplug_Validation.yaml` LAVA definition.
