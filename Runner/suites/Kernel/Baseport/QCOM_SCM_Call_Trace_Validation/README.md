# QCOM_SCM_Call_Trace_Validation

Drives SCM calls into TrustZone from userspace and uses the `qcom_scm`
tracepoints (`drivers/firmware/qcom/qcom_scm_trace.h`) to prove that each call
was issued, completed, and returned success from both the kernel and firmware.

```sh
cd Runner/suites/Kernel/Baseport/QCOM_SCM_Call_Trace_Validation
./run.sh
```

Needs root, tracefs, and a kernel with the `qcom_scm:scm_smc_request` and
`qcom_scm:scm_smc_done` tracepoints. Without them the result is SKIP. The
suite uses a private tracefs instance, so other tracing on the target is not
disturbed. The instance is removed on exit.

Two userspace-visible paths are exercised:

- **Download mode.** The current `download_mode` module parameter of
  `qcom_scm` is written back unchanged. The kernel then calls
  `qcom_scm_set_download_mode()`. When the SCM node has `qcom,dload-mode`,
  this is an IO read (`05:01`) and an IO write (`05:02`) of the TCSR register.
  Otherwise it is an `06:01` availability query. The value is read back and
  restored if it changed. The download mode is never altered.
- **QSEECOM.** When the `qcom_qseecom_uefisecapp` driver is bound, one EFI
  variable is read from efivarfs. That read is served by the TrustZone
  uefisecapp, and each QSEECOM call must complete with kernel result 0.

FAIL is reported when an expected call is missing, a kernel or firmware status
is non-zero, a request never completes, a waitqueue sleep is never resumed,
the trace instance overruns, the EFI variable read fails, or the kernel logs
an SCM error during the calls, or a fault whose header or call trace is in
the SCM, QSEECOM or uefisecapp drivers. Other kernel faults in the window are
printed as a warning and saved in `kernel-other-faults.log`, but do not fail
the test.

Download mode semantics, such as mode values, the kernel command line and
`minidump_dest`, belong to the download mode suites. This suite uses the
parameter only as a trigger for SCM calls.

Evidence is stored under `results/QCOM_SCM_Call_Trace_Validation/run-*/` in
the invocation directory: `trace.txt`, the parsed `calls.txt` and the kernel
log for the test window.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
