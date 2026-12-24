Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# DCC Software Trigger Capture

Validates that the Qualcomm Data Capture and Compare (DCC) engine captures
register contents into its SRAM when the software trigger fires.

The test:

1. Locates the DCC debugfs interface (`/sys/kernel/debug/qcom_dcc`, the
   driver's kbuild module name, or any debugfs directory with the same
   layout) and the
   `/dev/dcc_sram` device, loading `qcom-dcc` and `qcom-dcc-dev` when they are
   modules, and saves the configuration of every link list.
2. Selects the highest link list that has no configuration and is disabled.
3. Reads one word at the base of the enabled `qcom,*-gcc` device-tree node,
   the GPLL0 mode register in the always-on CX domain (the qcs615 default
   list reads it too), or `--address` on the AHB bus. No other register is
   ever read, because reading an unclocked register can hang the bus.
4. Disables the kernel default lists for the capture. They are meant for
   crash-time capture, and a software trigger with them enabled reset
   lemans, monaco, kodiak, pakala and shikra boards. A disabled list keeps
   its SRAM space (qualcomm-linux/kernel#1722), so the test then writes
   `config_reset`, which frees the SRAM and clears every list. With no list
   enabled, the driver refills the SRAM with its 0xdededede poison when the
   test list is enabled.
5. Programs `R <address> <words> <bus>`, checks that the driver reads it back in its
   normalized form, enables the list and checks `ready`.
6. Fires the software trigger and checks that the SRAM changed and that at
   least `<words>` poison words were replaced by captured data. A second
   trigger must also succeed.
7. Disables the list, restores the saved configuration of every list (DCC has
   no per-list delete, so all lists are reset and replayed) and checks that
   debugfs matches the saved state.
8. Fails on DCC errors, oopses or `BUG:` lines in the kernel log during the
   test.

```sh
cd Runner
./run-test.sh DCC-Software-Trigger-Capture
```

Direct options:

```sh
./run.sh --list auto|N --address 0xADDR --words N
```

`--words` accepts 1 to 127 with `--address` and defaults to 1. The GCC
register is always captured as one word, so `--words` greater than 1
without `--address` is rejected with `FAIL`.

## Prerequisites

- `CONFIG_QCOM_DCC` and `CONFIG_QCOM_DCC_DEV`. In the Qualcomm kernel these
  are only set by `qcom_debug.config`, which meta-qcom applies to
  `DEBUG_BUILD` images: the `debug` image profile, published by its Extended
  Build. Other images, catchall included, report `SKIP`.
- debugfs. The test mounts it when needed and unmounts it afterwards.
- A SoC with a DCC configuration in `qcom-dcc-dev`. The driver logs
  `DCC: Invalid SoC ID` for other SoCs, which gives `SKIP`.

## Results

- `PASS`: captured data replaced the poison, and the lists were restored.
- `FAIL`: an instruction, enable, trigger or restore failed, the SRAM did not
  change, or the kernel logged DCC errors.
- `SKIP`: DCC is not built, this SoC has no DCC configuration, no link list is
  free, no GCC node is found and `--address` was not given, or the SRAM has
  no room for the test list even after `config_reset` (the driver clears the
  SRAM on that enable; the lists are restored before `SKIP` is reported).

Evidence is written under `results/DCC-Software-Trigger-Capture/`. It includes
the saved list configuration and SRAM dumps taken before and after the trigger.
