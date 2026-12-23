Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# DCC Concurrent Capture

Validates the Qualcomm Data Capture and Compare (DCC) driver with several
clients at once, as a debug agent that polls DCC state while captures run
would use it.

The test:

1. Locates DCC and saves the configuration of every link list, as
   DCC-Software-Trigger-Capture does, and disables the kernel default lists
   for the run (a software trigger with them enabled reset several boards).
2. Programs the two highest free lists with the same safe read (one word of
   the GCC GPLL0 mode register by default) and enables both, the dual-list
   SRAM capture of the Axiom DccDualSramSinksSW case.
3. Starts these workers together and waits for every one of them:
   - one software trigger loop (`--triggers`);
   - `--readers` debugfs readers, alternating between the two lists, that
     read the list's `config` and `enable` and the global `ready` file;
   - `--sram-readers` readers that dump `/dev/dcc_sram`;
   - with `--load 1`, a finite busy loop on every online CPU.
4. Checks that every trigger succeeded, that every config read returned the
   programmed instruction with the list enabled and DCC ready, that every
   SRAM dump succeeded with the same size, and that both lists replaced SRAM
   poison words with captured data.
5. Disables both lists, restores every list from the saved configuration and
   checks the kernel log for qcom-dcc errors and fault blocks.

The driver serializes triggers and debugfs accesses with one mutex, so no
read may fail or return a partial state while triggers run.

## Prerequisites

- A debug build (`CONFIG_QCOM_DCC`, `CONFIG_QCOM_DCC_DEV` from
  `qcom_debug.config`, meta-qcom `DEBUG_BUILD=1`). Other images SKIP.
- Root, debugfs, a SoC listed by `qcom-dcc-dev` and two free link lists.

## Usage

```sh
cd Runner/suites/Kernel/DEBUG/DCC-Concurrent-Capture
./run.sh
./run.sh --triggers 500 --readers 8 --load 0
```

| Option | Default | Meaning |
|---|---|---|
| `--triggers N` | 200 | Triggers fired by the trigger worker |
| `--readers N` | 4 | Concurrent config readers |
| `--reads N` | 300 | Reads per config reader |
| `--sram-readers N` | 2 | Concurrent SRAM dump readers |
| `--sram-reads N` | 50 | Dumps per SRAM reader |
| `--load 0\|1` | 1 | Busy loop on every online CPU during the run |
| `--address 0xADDR` | GCC GPLL0 mode register | Register both lists capture |
| `--words N` | 1 | Words per list with `--address` |

Evidence is written under `results/DCC-Concurrent-Capture/`: per-worker
result files, worker exit statuses, SRAM images before and after, and the
kernel log window.
