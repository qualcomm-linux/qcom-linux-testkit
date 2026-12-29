Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# Memory_Dump_SPR_Config_Validation

Validates runtime configuration of the per-CPU SPR (system register) dump
lists in the Qualcomm Memory Dump V2 driver
(`drivers/firmware/qcom/memory_dump_v2.c`): after a crash, firmware saves the
SPRs listed for each CPU into that CPU's dump region.

`memory_dump_dev.c` registers the `msm_mem_dump` device with the SoC's dump
table. The table is fixed when the driver probes: its dump regions cannot be
added, removed or disabled at runtime, only the SPR lists inside the SPR
regions can be changed. Only some SoC tables have SPR dump regions
(`spr-cpu<N>`: hamoa, glymur, nord, hawi, maili and eliza), because they use a
large amount of memory. This is intended, and the downstream driver is not
planned to change before the switch to the upstream memory dump driver
(qualcomm-linux/kernel#1720). Other SoCs report SKIP. A SoC with SPR regions
gets these attributes:

| Attribute | Behavior in the driver |
|---|---|
| `spr_config` | Write `<spr> <cpu>` to add an SPR to that CPU's list. Read lists every CPU's SPRs in order. |
| `sprs_register_reset` | Write `1` to empty every CPU's list; any other value is rejected. |
| `sprs_format_version` | Shows the data format version of each CPU's SPR region, 1 after probe and reset. |

The test requires:

- `sprs_format_version` lists each CPU with an SPR region (CPU numbers below
  12) with format version 1;
- `spr_config` rejects a request with one value, a CPU number of 12 or more, a
  negative CPU number and non-numeric input, and none of them adds an SPR;
- SPRs added for every CPU, two on the first one, are listed for their CPU in
  the order added;
- `sprs_register_reset` rejects 0 and keeps the lists, and 1 empties every
  list and keeps the format versions;
- one CPU's list is bounded by its dump region: adding SPRs eventually fails
  with ENOMEM, the list keeps every accepted SPR, and after a reset the CPU
  accepts SPRs again;
- the lists are empty at the end, and the kernel logs no fault for the driver
  during the test. Other kernel faults in that window are printed as a
  warning and saved in `kernel-other-faults.log`, but do not fail the test.

The test needs root and an empty list at start. When SPR collection is
already configured it prints the configured `<cpu> <spr>` entries, skips the
checks and leaves the lists unchanged. Otherwise it empties the lists at the
end, as they were at start, and confirms that `spr_config` lists no SPR. That
cleanup also runs when the test fails early or is interrupted (HUP, INT or
TERM), and an interrupted run reports FAIL. A cleanup that cannot empty the
lists is reported as a FAIL with the remaining entries.

Each check prints what it verified, with the CPU and SPR counts. On a FAIL
the test also prints the evidence behind it: the expected and listed
`<cpu> <spr>` entries, the format versions or the kernel fault block. The
full files remain in the evidence directory.

It reports SKIP when the kernel does not enable `CONFIG_QCOM_MEMORY_DUMP_V2`
and `CONFIG_QCOM_MEMORY_DUMP_DEV` (FAIL with `--required 1`), when the SoC
has no dump table, and when its dump table has no SPR regions. The debug
distribution enables Memory Dump V2 through `qcom_debug.config`. The test
does not crash the target: whether firmware saves the configured SPRs needs a
crash dump.

## Usage

```sh
./run.sh
./run.sh --required 1
./run.sh --fill-limit 8192
```

| Option | YAML parameter | Default | Meaning |
|---|---|---|---|
| `--required 0\|1` | `REQUIRED` | `0` | `1` fails when Memory Dump V2 is not enabled |
| `--fill-limit N` | `FILL_LIMIT` | `4096` | Most SPRs added to one CPU while checking that its list is bounded |

Evidence is written to `./results/Memory_Dump_SPR_Config_Validation/run-*`
and the result to `./Memory_Dump_SPR_Config_Validation.res`.
