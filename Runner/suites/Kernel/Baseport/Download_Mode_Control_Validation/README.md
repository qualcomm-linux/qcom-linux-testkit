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

By default every mode the driver accepts is switched to: off, full, mini and
full,mini (`full+mini` on the command line). The minidump modes are switched
only when an enabled `qcom,scm` node declares `qcom,dload-mode` (the TCSR
register whose mode bits qcom_scm programs; without it the kernel sends only
an on/off SCM call, so `mini` would be applied as a full dump) and an `sram`
phandle to the minidump configuration SRAM that the boot firmware reads.
Otherwise mini and full,mini are recorded as SKIP with the devicetree
evidence, and the other modes still decide the result. A passing `mini`
switch does not prove that a minidump is collected.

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
| `--modes` | `off,full,mini,full+mini` | Modes to switch through: off, full, mini, full+mini |

Evidence is written to `./results/Download_Mode_Control_Validation/run-*` and
the result to `./Download_Mode_Control_Validation.res`.

## Image applicability

Traced at meta-qcom 57fe715f and meta-qcom-distro 6e214da. Every image runs
the linux-qcom 6.18 kernel (`recipes-kernel/linux/linux-qcom_6.18.bb`, SRCREV
76cf458b). It is configured from `defconfig`, `kernel/configs/hardening.config`,
`arch/arm64/configs/prune.config` and `arch/arm64/configs/qcom.config`. Two
builds add fragments:

- debug (`ci/debug.yml`, `DEBUG_BUILD = "1"`): `kernel/configs/debug.config`
  and `arch/arm64/configs/qcom_debug.config`;
- RT (`linux-qcom-rt_6.18.bb`): `arch/arm64/configs/rt.config`.

The base image is `qcom-multimedia-image`. The overlay image is
`qcom-multimedia-proprietary-image`, which does `require
qcom-multimedia-image.bb`, so userspace is the same on both. The distro sets
`INIT_MANAGER = "systemd"` in `conf/distro/include/qcom-base.inc`.

| Image | Verdict | Packaging |
|---|---|---|
| base | runs | `CONFIG_QCOM_SCM` is selected by the `drivers/soc/qcom` drivers (built in); no fragment sets `CONFIG_QCOM_SCM_DOWNLOAD_MODE_DEFAULT`, so the board boots with download mode off |
| overlay | runs | as base |
| debug | runs | as base; `qcom_debug.config` does not change download mode |
| RT | runs | as base |

Whether `mini` is accepted depends on the boot firmware, not the image. When the
firmware does not support it, the mini SKIP prints the evidence.
