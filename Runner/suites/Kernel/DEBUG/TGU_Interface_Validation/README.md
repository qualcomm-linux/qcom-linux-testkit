# TGU_Interface_Validation

Validates the sysfs interface of the Qualcomm Trigger Generation Unit (TGU,
`drivers/hwtracing/qcom/tgu.c`, `CONFIG_QCOM_TGU`). The TGU is the hardware
that monitors QDSS sense inputs and raises triggers. Its ABI is documented in
`Documentation/ABI/testing/sysfs-bus-amba-devices-tgu`.

```sh
cd Runner/suites/Kernel/DEBUG/TGU_Interface_Validation
./run.sh
```

The suite needs root. For every enabled `qcom,tgu` node in the runtime device
tree, it checks:

1. The AMBA device is bound to the `qcom-tgu` driver.
2. `enable_tgu` and `reset_tgu` exist.
3. The dataset groups follow the ABI:
   - `step<N>_priority[0-3]`, `step<N>_condition_decode`,
     `step<N>_condition_select` with its `default` register, `step<N>_timer`
     and `step<N>_counter`;
   - steps are numbered from 0 and expose the same groups and register counts;
   - registers are contiguous from `reg0` and within the hardware limits.
4. One register of each group, in the first and last step, stores and reads
   back `0x5a5a5a5a`, `0xa5a5a5a5` and `0x0`. It rejects non-numeric input
   and keeps its value.
5. `reset_tgu` rejects `0` and `2`. Writing `1` resets every condition decode
   register to the NOT value `0x1000000` and every other register to `0x0`.
   The TGU stays disabled.
6. The kernel logs no TGU error or fault during the test.

A TGU that is already enabled is in use. Only its binding and layout are
checked, and that TGU is recorded as SKIP. Before any write, the dataset of
each TGU is saved, and it is restored afterwards, also on interruption.
Because the TGU stays disabled, the writes only change the driver's shadow
table and never program a trigger into hardware. Without a `qcom,tgu` node
the result is SKIP.

## Where TGU nodes come from

On qcom-next the `qcom,tgu` nodes exist only in the SoC `*-staging.dtso`
overlays (for example `lemans-staging.dtso`). They move to the base SoC
DTSIs only after the upstream TGU device tree patch is accepted. The UEFI
configuration decides whether a board boots a `-staging` DTB configuration,
and CI images do not, so this suite reports SKIP on CI boards until then.

Evidence is stored under `results/TGU_Interface_Validation/run-*/` in the
invocation directory: the matched nodes, the saved dataset, layout problems,
reset differences and the kernel log for the test window.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
