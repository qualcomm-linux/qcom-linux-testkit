# TGU_Enable_Disable_Validation

Enables and disables each Qualcomm Trigger Generation Unit (TGU,
`drivers/hwtracing/qcom/tgu.c`) through `enable_tgu`. It checks the
transitions the driver must reject and the runtime PM reference that
enabling holds.

```sh
cd Runner/suites/Kernel/DEBUG/TGU_Enable_Disable_Validation
./run.sh
```

The suite needs root. It SKIPs when the device tree has no enabled `qcom,tgu`
node or when a TGU is already enabled by another user. For each TGU:

1. The dataset is saved. `reset_tgu` then loads the neutral dataset (NOT
   condition decodes, zero priorities, timers and counters), so enabling
   programs no live trigger condition.
2. Enabling succeeds and reads back `1`. With runtime PM, the device must be
   `active` while enabled.
3. A second enable and the value `2` are rejected while enabled. A second
   disable and the value `2` are rejected while disabled.
4. After disabling, a device that was runtime suspended before must return to
   `suspended` within 5 seconds. Otherwise enabling leaked a PM reference.
5. The kernel logs no TGU error or fault during the test.

The TGU is left disabled and its saved dataset is restored, also on
interruption. `TGU_Interface_Validation` covers binding, layout, dataset
registers and reset semantics, `TGU_Enable_Concurrency` concurrent enablers
and `TGU_Enable_Disable_Stability` repeated cycles.

## Where TGU nodes come from

On qcom-next the `qcom,tgu` nodes exist only in the SoC `*-staging.dtso`
overlays (for example `lemans-staging.dtso`). They move to the base SoC
DTSIs only after the upstream TGU device tree patch is accepted. The UEFI
configuration decides whether a board boots a `-staging` DTB configuration,
and CI images do not, so this suite reports SKIP on CI boards until then.

Evidence is stored under `results/TGU_Enable_Disable_Validation/run-*/` in
the invocation directory.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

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
| base | runs where the devicetree has TGU nodes | `CONFIG_QCOM_TGU=m` is in `arch/arm64/configs/qcom.config`, which every image uses |
| overlay | as base | as base |
| debug | as base | as base; `qcom_debug.config` adds DCC and Memory Dump V2, not TGU |
| RT | as base | as base |

The `qcom,tgu` nodes at 76cf458b exist only in the `*-staging` devicetree
overlays (glymur, kodiak, lemans, monaco, talos, x1). The firmware's board id
selects the FIT configuration, so the image does not decide whether the nodes
are present. With no enabled node the suite gives SKIP and prints the config,
driver and node count. When a node is present but the driver did not bind, the
suite gives FAIL.
