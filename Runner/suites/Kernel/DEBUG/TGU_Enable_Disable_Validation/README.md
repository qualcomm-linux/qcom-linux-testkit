# TGU_Enable_Disable_Validation

Enables and disables each Qualcomm Trigger Generation Unit (TGU,
`drivers/hwtracing/qcom/tgu.c`) through `enable_tgu`. It checks the
transitions the driver must reject and the runtime PM reference that
enabling holds.

```sh
cd Runner/suites/Kernel/DEBUG/TGU_Enable_Disable_Validation
./run.sh
./run.sh --cycles 50 --writers 8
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
5. `--writers` processes (default 4, range 2-16) write `1` concurrently.
   Exactly one may succeed. A single disable must then release the unit, and
   a further disable must be rejected.
6. `--cycles` enable/disable cycles (default 20, range 1-999) each read back
   the expected state.
7. The kernel logs no TGU error or fault during the test.

The TGU is left disabled and its saved dataset is restored, also on
interruption. `TGU_Interface_Validation` covers binding, layout, dataset
registers and reset semantics.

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
