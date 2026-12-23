Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# DCC Software Trigger Stability

Repeats the Qualcomm Data Capture and Compare (DCC) software-trigger
lifecycle on one free link list for a bounded number of cycles or seconds,
and checks every cycle and the system across the run.

The suite validates the flow the DCC maintainers support on qcom-next, where
DCC is a debug feature enabled through the overlay and its lists are defined
by a device driver (qualcomm-linux/kernel#1722): the driver-defined lists are
present, and every cycle runs `config_reset`, programs the test list, enables
it, fires the software trigger and reads the capture back from the SRAM.
Enabling and disabling a list again and again without `config_reset` does not
give its SRAM back, and it is not a supported flow, so the suite does not
test it and no verdict depends on it. The console prints the validated flow
on a `[FLOW]` line.

Each cycle:

1. Runs `config_reset`, which deletes every list's configuration and rewinds
   the SRAM placement, and programs the test list again.
2. Enables the test list. With no other list enabled, the driver refills the
   SRAM with its 0xdededede poison and places the list's linked list in it.
   The SRAM word where the list was placed is recorded.
3. Checks that the list reads enabled and DCC reads ready.
4. Fires the software trigger and checks that at least `<words>` poison
   words were replaced by captured data.
5. Disables the list, fires the trigger again and checks that the SRAM is
   unchanged: a disabled list captures nothing.

The run stops at the first failing cycle and reports it. Afterwards it
checks that:

- the list was placed at the same SRAM word on every cycle, as
  `config_reset` rewinds the placement;
- allocated file handles, slab, kernel-held memory and the task count did not
  grow beyond the limits;
- the DCC debugfs device and `/dev/dcc_sram` stayed registered;
- every link list matches the configuration saved before the test;
- the kernel log has no qcom-dcc errors or fault blocks.

The register and list selection are the same as in
DCC-Software-Trigger-Capture: the highest unconfigured list and one word of
the GCC GPLL0 mode register, read over AHB. The kernel default lists are
disabled for the run, because a software trigger with them enabled reset
several boards, and are restored afterwards.

## Prerequisites

- A debug build: `CONFIG_QCOM_DCC` and `CONFIG_QCOM_DCC_DEV` come from
  `qcom_debug.config`, applied by the meta-qcom debug image profile
  (`DEBUG_BUILD=1`). Other images SKIP.
- Root, debugfs and a SoC listed by `qcom-dcc-dev`.

## Usage

```sh
cd Runner/suites/Kernel/DEBUG/DCC-Software-Trigger-Stability
./run.sh --duration 120
./run.sh --iterations 500 --duration 0 --list 6
```

| Option | Default | Meaning |
|---|---|---|
| `--iterations N` | 0 (no limit) | Cycles to run |
| `--duration S` | 120 | Seconds to run, the first limit reached stops the run |
| `--list auto\|N` | auto | Link list to cycle |
| `--address 0xADDR` | GCC GPLL0 mode register | Register to capture over AHB |
| `--words N` | 1 | Words to capture with `--address` |
| `--health-every N` | 25 | Cycles between resource checks |
| `--max-file-growth N`, `--max-task-growth N`, `--max-slab-growth-kb N`, `--max-kernel-growth-kb N` | 256, 32, 16384, 65536 | Allowed resource growth |

Evidence is written under `results/DCC-Software-Trigger-Stability/`:
`iterations.tsv` (per-cycle result, time, SRAM placement, captured words),
`resources.tsv`, the SRAM images of a failing cycle and the kernel log
window.
