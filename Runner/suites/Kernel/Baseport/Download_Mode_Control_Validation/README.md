Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# Download_Mode_Control_Validation

Validates runtime control of crash dump collection through the qcom_scm
`download_mode` and `minidump_dest` parameters
(`/sys/module/qcom_scm/parameters`, `drivers/firmware/qcom/qcom_scm.c`),
without crashing the target.

The test reports SKIP when qcom_scm has no `download_mode` parameter. It then
requires:

- `download_mode` to report off, full, mini or full,mini;
- the value to match `qcom_scm.download_mode=` on the kernel command line,
  when it is set there;
- no download mode failure in this boot's kernel log.

As root, it also requires:

- each mode in `--modes` to be accepted and read back without a
  kernel-logged failure; the kernel only logs a mode the firmware did not
  take, so the log is checked after each write. The read-back is the
  kernel's cached value, so the register state the firmware acts on is not
  confirmed;
- an invalid value to be rejected without changing the mode;
- `minidump_dest`, when present, to report usb or storage and reject an
  invalid destination.

The original mode is restored on exit.

`mini` reads back even when the boot firmware does not support minidumps, so
a passing `mini` switch does not prove that a minidump is collected.

The log also reports the SDI state: `disabled` when `qcom_scm` requested
the secure debug image disable at probe (boot-time download mode off or
`qcom,sdi-enabled` in the devicetree; the result is not logged), otherwise
`firmware-default`. A runtime `download_mode` write never changes SDI.

## Usage

```sh
./run.sh
./run.sh --modes off,full,mini
```

| Option | Default | Meaning |
|---|---|---|
| `--modes` | `off,full` | Modes to switch through: off, full, mini, full+mini |

Evidence is written to `./results/Download_Mode_Control_Validation/run-*` and
the result to `./Download_Mode_Control_Validation.res`.
