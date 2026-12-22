# QCOM_SCM_Driver_Validation

Checks that the Qualcomm Secure Channel Manager driver (`qcom_scm`,
`drivers/firmware/qcom/qcom_scm.c`) is ready to carry calls into TrustZone.

```sh
cd Runner/suites/Kernel/Baseport/QCOM_SCM_Driver_Validation
./run.sh
```

The suite needs no root and changes nothing on the target. It checks:

1. The runtime device tree has an enabled `qcom,scm` node. Without one the
   target has no SCM interface and the result is SKIP.
2. That node's platform device is bound to the `qcom_scm` driver. An unbound
   node is FAIL. The `CONFIG_QCOM_SCM` value is logged when the kernel config
   is readable.
3. The boot log has the `qcom_scm: convention:` line that probe prints after
   querying TrustZone for its calling convention. This is checked only when
   the kernel log still reaches early boot; otherwise a warning is logged.
4. The boot log has no qcom_scm, QSEECOM or QTEE error, such as a download mode
   address, waitqueue or QSEECOM initialisation failure. A uefisecapp client
   whose probe fails with -16 lost the efivars registration to another
   provider. That provider still serves EFI variables, so this case is only a
   warning.
5. When the node describes an interrupt, `/proc/interrupts` has the
   `qcom-scm` waitqueue interrupt. Firmware can also report the interrupt, so
   an entry without a DT interrupt passes and its absence is only logged.

Evidence is stored under `results/QCOM_SCM_Driver_Validation/run-*/` in the
invocation directory: the matched node, the boot log, SCM errors and the
module parameters. `QCOM_SCM_Call_Trace_Validation` and
`QCOM_SCM_Concurrent_Call_Validation` check that calls actually complete.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
