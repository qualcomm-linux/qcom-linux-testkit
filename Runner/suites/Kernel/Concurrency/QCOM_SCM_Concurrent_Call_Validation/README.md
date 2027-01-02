# QCOM_SCM_Concurrent_Call_Validation

Issues SCM calls into TrustZone from several CPUs at the same time. An
atomic SCM call must be in flight together with another SCM call, each call
must still complete successfully, and none may be lost or left stuck.

```sh
cd Runner/suites/Kernel/Concurrency/QCOM_SCM_Concurrent_Call_Validation
./run.sh
./run.sh --workers 4 --iterations 50
./run.sh --smcinvoke-client /opt/minkipc/smcinvoke_client
```

`--workers` sets the number of download mode writers. The default is the
number of online CPUs, at most 8, and the range is 1-99. Each writer is pinned
to its own CPU with `taskset` when the image has it. `--iterations` sets the
writes per worker. The default is 25 and the range is 1-999. Each write puts
the current `qcom_scm` `download_mode` back unchanged, so the download mode is
never altered. The kernel module parameter lock serializes the writes, so
they never overlap each other. Two more workers are an independent SCM
caller, the readers:

- where a TrustZone uefisecapp client serves efivarfs, they read an EFI
  variable. With `qcom_qseecom_uefisecapp` the reads are QSEECOM calls (owner
  48); with the QTEE client `qcom-tee-uefisecapp` they are QTEE object
  invocations (owner 50, service 0x06);
- otherwise, where QTEE is bound (the `qcomtee` driver, kernel log
  `qcomtee: QTEE version ...`), they run the MinkIPC diagnostic
  `smcinvoke_client -d 1`, which only queries the TrustZone heap information
  and loads no TA. Each run must exit 0 and print `TEST PASSED!`, and is
  limited to 20 s where `timeout` is available. Its QTEE object invocations
  are owner 50, service 0x06 calls. `smcinvoke_client` comes from the image
  (the `minkipc` package, which `packagegroup-qcom-security` pulls in); the
  suite looks at `--smcinvoke-client`, then `$SMCINVOKE_CLIENT`, then `PATH`
  and the MinkIPC install directories, and needs `/dev/tee0`.

The readers start first, the writers start once each reader has completed a
read, and the readers go on until the writers finish (at least
`--iterations` and at most 40 times `--iterations` reads each after the
writers start). Their calls are standard calls that run alongside the atomic
IO calls made for the writes, which do not take `qcom_scm_lock`.

The overlap is computed from the trace: a call is in flight from its
`scm_smc_request` to the `scm_smc_done` that the same task logs for it. Only
overlap with an atomic call among the calls in flight counts. Standard calls
are serialized by `qcom_scm_lock`, but `scm_smc_done` is traced after the
unlock, so the next standard caller's request can appear before the previous
done. The log reports those lock handoffs separately and they never PASS the
check. The log also prints the overlap opportunity: the atomic calls requested
between the first standard request and the last standard done, and the share
of that span with a standard call in flight. Their product is the number of
overlaps expected by chance.

The result is SKIP, with the reason, when the image cannot show concurrent
SCM calls:

- there is no second caller: QTEE is not bound and no uefisecapp client
  serves efivarfs. When the uefisecapp client lost the efivars registration
  to the EFI runtime services (probe -16), the reason says so: their
  TrustZone calls bypass `qcom_scm`;
- QTEE is bound but `smcinvoke_client` or `/dev/tee0` is missing (install
  `minkipc` or pass `--smcinvoke-client`);
- no atomic call was traced, so every call was a standard call, which
  `qcom_scm_lock` serializes;
- fewer than 5 overlaps were expected by chance, for example with a small
  `--iterations` (raise it).

Needs root, tracefs and the `qcom_scm:scm_smc_request` and
`qcom_scm:scm_smc_done` tracepoints; without them the result is SKIP. The
suite records the calls in a private tracefs instance with a 4 MiB per-CPU
buffer.

FAIL is reported when:

- no atomic call overlapped another call, although at least 5 overlaps were
  expected by chance from the atomic calls made while the readers' standard
  calls ran (the counts are on the FAIL line);
- any write or read fails, or the download mode differs afterwards;
- `--smcinvoke-client` or `$SMCINVOKE_CLIENT` names no executable file
  while QTEE is bound and no EFI variable reader is available;
- the trace instance dropped events;
- fewer SCM calls completed than writes or reads issued;
- any download mode call returned a non-zero kernel or firmware status, a
  QSEECOM call a non-zero kernel status, or a QTEE call a non-zero kernel or
  QTEE status;
- a request the test drove (a download mode call, or a call of the
  concurrent QSEECOM or QTEE reader) never completed, or a waitqueue sleep
  was never resumed. Calls of other kernel clients that are still in flight
  when the trace stops (for example a remoteproc PAS call, owner 2 svc:cmd
  02:05) are printed with their function but do not fail the test;
- the calls came from a single CPU although several workers were pinned;
- the kernel logged an SCM error, or a fault, lockup, RCU stall or hung task
  whose header or call trace is in the SCM, QSEECOM, uefisecapp or QTEE
  drivers. Other kernel faults in the window are printed as a warning and
  saved in `kernel-other-faults.log`, but do not fail the test;
- the run is interrupted (INT, TERM or HUP).

Evidence is stored under `results/QCOM_SCM_Concurrent_Call_Validation/run-*/`
in the invocation directory: per-worker and per-reader logs, pinning results,
the output of the first failed `smcinvoke_client` run, `trace.txt`,
the parsed `calls.txt`, the kernel log for the test window and its fault
blocks (`kernel-faults.log`, `kernel-other-faults.log`).

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
