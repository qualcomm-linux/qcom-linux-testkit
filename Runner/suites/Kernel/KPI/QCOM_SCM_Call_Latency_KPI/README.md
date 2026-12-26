# QCOM_SCM_Call_Latency_KPI

Measures how long SCM calls into TrustZone take, per call type, from the
`qcom_scm` tracepoints (`drivers/firmware/qcom/qcom_scm_trace.h`).

```sh
cd Runner/suites/Kernel/KPI/QCOM_SCM_Call_Latency_KPI
./run.sh
./run.sh --samples 200 --max-median-us 500
```

The workload runs in one process. It first makes `--warmup` untraced
operations, then `--samples` traced ones of each kind:

- Writes of the current `qcom_scm` `download_mode` back unchanged. Each
  write makes the IO read and write calls of the download mode register, or
  the boot service availability query.
- Where `qcom_qseecom_uefisecapp` serves efivarfs, reads of one EFI variable,
  which make QSEECOM calls.

A call's latency is the time from its first `scm_smc_request` to its
`scm_smc_done`, in the private trace instance's `mono` clock. It includes
firmware interruptions, waitqueue sleeps, busy retries and the tracepoint
overhead. It excludes the wait for the `qcom_scm` call lock.

`kpi.tsv` lists the owner, the `svc:cmd` call, the sample count, and the
median, minimum and maximum in microseconds for every call type seen. The log
repeats the table. `provenance.tsv` records the kernel, image, governor, trace
clock and workload. Each expected call type needs at least `--samples`
latencies, and every call must complete with kernel result 0.

`--max-median-us` is an optional goal that FAILs any call type whose median is
above it. It is not set by default.

Needs root, tracefs and the `qcom_scm` tracepoints; without them the test
reports SKIP. Evidence is under `./results/QCOM_SCM_Call_Latency_KPI/run-*`.
