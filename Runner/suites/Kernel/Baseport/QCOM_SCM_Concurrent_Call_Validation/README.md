# QCOM_SCM_Concurrent_Call_Validation

Issues SCM calls into TrustZone from several CPUs at the same time. Each call
must still complete successfully, and none may be lost or left stuck.

```sh
cd Runner/suites/Kernel/Baseport/QCOM_SCM_Concurrent_Call_Validation
./run.sh
./run.sh --workers 4 --iterations 50
```

`--workers` sets the number of download mode writers. The default is the
number of online CPUs, at most 8, and the range is 1-99. Each writer is pinned
to its own CPU with `taskset` when the image has it. `--iterations` sets the
writes per worker. The default is 25 and the range is 1-999. Each write puts
the current `qcom_scm` `download_mode` back unchanged, so the download mode is
never altered. Where the `qcom_qseecom_uefisecapp` driver is bound, two more
workers read an EFI variable at the same time. Those reads mix QSEECOM calls
with the IO calls made for the writes.

Needs root, tracefs and the `qcom_scm:scm_smc_request` and
`qcom_scm:scm_smc_done` tracepoints; without them the result is SKIP. The
suite records the calls in a private tracefs instance with a 4 MiB per-CPU
buffer.

FAIL is reported when:

- any write or read fails, or the download mode differs afterwards;
- the trace instance dropped events;
- fewer SCM calls completed than writes or reads issued;
- any call returned a non-zero kernel or firmware status;
- a request never completed or a waitqueue sleep was never resumed;
- the calls came from a single CPU although several workers were pinned;
- the kernel logged an SCM error, a fault or a hung task.

Evidence is stored under `results/QCOM_SCM_Concurrent_Call_Validation/run-*/`
in the invocation directory: per-worker logs and pinning results, `trace.txt`,
the parsed `calls.txt` and the kernel log for the test window.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
