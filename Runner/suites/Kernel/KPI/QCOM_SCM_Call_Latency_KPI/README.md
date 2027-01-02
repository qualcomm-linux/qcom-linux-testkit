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
  the boot service availability query, followed by the set-download-mode
  call (`01:10`) when the firmware offers it; that call is judged and timed
  too when it appears.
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
latencies, and every call of the test must complete with kernel and
firmware result 0 (the traced `ret` and `res_to_callee`), so a call the
firmware rejected is never timed. Calls of other kernel users in the window,
such as the PAS calls of a remoteproc restart, are printed (`calls-foreign`)
and not judged, and `--max-median-us` applies to the test's own call types.
A fault block in the SCM call path in the kernel log of the measurement is a
FAIL too, and so is a kernel log that cannot be read. `qcom_scm` error lines
are printed and judged by `QCOM_SCM_Call_Stability_Validation`.

The log prints each operation and tracefs write as a command (`[CMD]`) before
it runs, the kernel log scan with its source, window, rules, benign and
counted lines and a summary (`[kernel-scan]`), the call counts per type, the
requests that never completed, the failed calls, the 20 slowest calls and the
last 20 kernel log lines of the measurement, so a FAIL can be read from the
console alone.

`--max-median-us` is an optional goal that FAILs any of the test's call types
whose median is above it. It is not set by default.

Needs root, tracefs and the `qcom_scm` tracepoints; without them the test
reports SKIP. Evidence is under `./results/QCOM_SCM_Call_Latency_KPI/run-*`.

## Image applicability

Traced at meta-qcom 86333f14. Every image runs the default kernel provider,
`linux-qcom-next` (`PREFERRED_PROVIDER_virtual/kernel ?= "linux-qcom-next"` in
`conf/machine/include/qcom-base.inc`; `recipes-kernel/linux/linux-qcom-next_git.bb`,
SRCREV 40a0ee4d). It is configured from `defconfig`,
`kernel/configs/hardening.config`, `arch/arm64/configs/prune.config` and
`arch/arm64/configs/qcom.config`. Two builds add fragments:

- debug (`ci/debug.yml`, `DEBUG_BUILD = "1"`): `kernel/configs/debug.config`
  and `arch/arm64/configs/qcom_debug.config`;
- RT (`linux-qcom-next-rt_git.bb`, which requires `linux-qcom-next_git.bb`):
  `arch/arm64/configs/rt.config`.

The `ci/linux-qcom-6.18.yml` variant builds `linux-qcom_6.18.bb` from the same
fragments and also carries `qcom_scm_trace.h`.

The base image is `qcom-multimedia-image`. The overlay image is
`qcom-multimedia-proprietary-image`, which does `require
qcom-multimedia-image.bb`, so userspace is the same on both. The distro sets
`INIT_MANAGER = "systemd"` in `conf/distro/include/qcom-base.inc`.

| Image | Verdict | Packaging |
|---|---|---|
| base | runs | `CONFIG_QCOM_SCM` is selected by the `drivers/soc/qcom` drivers (built in). `arch/arm64/configs/qcom.config` sets `CONFIG_FTRACE=y` and `CONFIG_FUNCTION_TRACER=y` (which selects tracing) over the `defconfig` `# CONFIG_FTRACE is not set`, so the `qcom_scm:scm_smc_request` and `scm_smc_done` tracepoints (`drivers/firmware/qcom/qcom_scm_trace.h`) exist. `taskset` comes from `util-linux` (`packagegroup-qcom-test-pkgs`) |
| overlay | runs | as base |
| debug | runs | `kernel/configs/debug.config` keeps `CONFIG_FTRACE=y`; it unsets only `CONFIG_FUNCTION_TRACER`, which these tracepoints do not need |
| RT | runs | as base; `rt.config` changes only preemption and RCU |
