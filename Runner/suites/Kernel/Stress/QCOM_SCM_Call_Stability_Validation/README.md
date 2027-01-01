# QCOM_SCM_Call_Stability_Validation

Issues SCM calls into TrustZone through `qcom_scm` repeatedly for a bounded
run, and checks the call trace of every iteration.

```sh
cd Runner/suites/Kernel/Stress/QCOM_SCM_Call_Stability_Validation
./run.sh
./run.sh --duration 0 --iterations 500
```

Each iteration writes the current `qcom_scm` `download_mode` back unchanged
once from every online CPU, pinned with `taskset` when the image has it. Each
write makes the calls of `qcom_scm_set_download_mode()`: an IO read and write
of the TCSR download mode register, or the boot service availability query,
followed by the boot service set-download-mode call (`01:10`) when the
firmware offers it.
Where `qcom_qseecom_uefisecapp` serves efivarfs, the iteration also reads one
EFI variable, which makes QSEECOM calls. The download mode is never altered.

An iteration passes when all of the following hold in its private trace
instance:

- Every operation succeeded.
- Each expected SCM call completed at least once per CPU, with kernel and
  firmware result 0, and was issued on every CPU.
- The EFI variable read made QSEECOM calls with kernel and firmware result 0.
- No call of the test is left pending and no waitqueue sleep is left
  unresumed.
- The trace dropped no events.

Only the calls the test makes are judged: the download mode calls (owner 2)
and, with an EFI variable, the QSEECOM calls (owner 48). Other kernel users
trace into the same window, for example the PAS calls of a remoteproc that
stops or restarts. Their calls are printed (`calls-foreign`), and one still
in flight when tracing stops is logged, not failed. An unresumed waitqueue
sleep is judged only when no such call was in flight.

`download_mode` must be unchanged and `qcom,scm` still bound to `qcom_scm`.
The run stops at the first failing iteration and keeps its trace. File
handles, tasks, slab and kernel stack plus page table memory must not grow
beyond the limits, and the
kernel must log no SCM error, and no fault or hung task whose stack is in the
SCM call path (faults elsewhere are logged as a warning). A kernel log that
cannot be read is a FAIL, since these checks could not be made.

The log prints each operation and tracefs write as a command (`[CMD]`) before
the loop, and the kernel log scan with its source, window, rules, benign and
counted lines and a summary (`[kernel-scan]`).

| Option | Default | Meaning |
| --- | --- | --- |
| `--iterations` | 0 | Iterations, 0 for no limit |
| `--duration` | 180 | Seconds, 0 for no limit |
| `--health-every` | 10 | Resource counter interval in iterations |
| `--max-file-growth` | 256 | Allowed growth of allocated file handles |
| `--max-slab-growth-kb` | 16384 | Allowed growth of slab memory |
| `--max-task-growth` | 32 | Allowed growth of the task count |
| `--max-kernel-mem-growth-kb` | 65536 | Allowed growth of kernel stack and page table memory |

Needs root, tracefs and the `qcom_scm` tracepoints; without them the test
reports SKIP. Evidence is under `./results/QCOM_SCM_Call_Stability_Validation/run-*`
(`iterations.tsv`, `resources.log`, the first and any failing iteration's
calls), and the result in `QCOM_SCM_Call_Stability_Validation.res`.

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
