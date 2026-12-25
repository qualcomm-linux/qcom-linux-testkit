# Remoteproc_Crash_Recovery_Validation

Injects one synthetic watchdog crash per round in each selected runtime DSP
through the remoteproc debugfs `crash` control and validates automatic
recovery: one crash/handling/recovery/boot sequence in the kernel log, the
processor running again, and its RPMsg channels, descendant bindings and
registered endpoints restored. Orderly stop/start is a separate suite,
`Remoteproc_Restart_Validation`.

Uses runtime discovery and image-provided tools on Yocto, Debian, Ubuntu and CentOS, including fixed-tool ramdisks. Missing optional tools or test assets produce SKIP. No packages are installed at runtime.

| Option | Default |
|---|---|
| `--timeout` | `60` |
| `--exercise` | `0` |
| `--processors` | `auto` |
| `--subsystem` | unset |
| `--rounds` | `1` |
| `--stable-seconds` | `2` |

Direct invocation remains passive unless `--exercise 1` and a subsystem or
explicit processor selection are provided. The YAML sets `EXERCISE=1`,
`SUBSYSTEM=dsp`, `TIMEOUT=30` and `ROUNDS=1`.

Run from this suite directory:

```sh
./run.sh
./run.sh --exercise 1 --subsystem adsp --rounds 1 --timeout 60
./run.sh --exercise 1 --subsystem dsp --rounds 1 --timeout 60
./run.sh --exercise 1 --processors cdsp --rounds 2 --timeout 60 --stable-seconds 2
```

Processor selection, DT classification and the RPMsg/child inventories are the
same as in `Remoteproc_Restart_Validation`, through the shared
`remoteproc_resolve_selection`, `remoteproc_wait_restored` and
`remoteproc_child_faults` helpers.

## What is injected

Writing the kernel-defined synthetic watchdog value `1` to the selected
instance's debugfs `crash` control calls `rproc_report_crash()`, which queues
the remoteproc crash handler and automatic recovery. It exercises the
recovery, firmware reload and child-device rebuilding paths. It does not cause
a firmware watchdog interrupt, validate crash-reason SMEM, reproduce a firmware
bug or validate dump contents. No processor index, SoC, firmware filename or
audio PCM is hardcoded.

The test uses debugfs already mounted at `/sys/kernel/debug` or `/debug` and
requires the selected instance's debugfs name to match sysfs. It does not mount
debugfs. Recovery must already be `enabled`, and coredump policy must be
`disabled` or `enabled`. Missing debugfs/crash support, disabled recovery or
`inline` coredumps SKIP that instance without changing policies. Inline
coredumps wait for userspace dump consumption and cannot provide bounded
automatic recovery here. Present but unreadable, conflicting or unwritable
controls FAIL. Sysfs policy controls are preferred, with debugfs policy
controls used on older kernels.

## Verdict

Before injection the processor must be running with its original firmware,
verified owner and bound driver. The readiness and baseline windows start at a
kmsg mark written by this suite (kernel_log_mark). A crash or fatal-error
report of the selected processor, or a fault block attributed to the
remoteproc, PAS/Q6V5, GLINK/RPMsg, QRTR/QMI, PDR, APR/GPR or FastRPC drivers,
in those windows FAILs before any injection. Crashes retained since boot, such
as an earlier deliberate injection, are not judged and stay in the artifacts,
so a healthy rerun on the same boot is valid.

The injected-crash window starts at a mark written just before the injection.
The crash is injected and its recovery awaited with remoteproc_crash_recover:
"handling crash" and "is now up" of the selected instance with the state
running again within `--timeout`. A timeout FAILs and records the tasks in
uninterruptible sleep (kernel_blocked_tasks). Each round then requires exactly
one selected watchdog report, one handling message, one recovery message and
one completed boot (remoteproc_check_crash_events), plus restored RPMsg
names/counts/drivers and descendant bindings/endpoints within `--timeout`.

Faults in the crash window are judged in two tiers. Fault blocks (BUG, Oops,
WARNING) attributed to the remoteproc and DSP client drivers listed above
FAIL, and fault blocks of other drivers are logged as a warning, as in the
readiness window. Remoteproc crash, watchdog, fatal-error and error lines of
any instance (further or sibling crashes), selected-owner shutdown failures
and system-wide kernel panics, hard lockups, RCU stalls and SErrors are
judged kernel-wide and FAIL, as are terminal child-driver faults, even if
recovery later succeeds. A missing sequence or an unreadable kernel log cannot
become PASS. Firmware, identity and recovery/coredump policies must be
unchanged after recovery.

## Cleanup

Cleanup never starts or resets a DSP to manufacture PASS. It passively waits
within `--timeout` for automatic running state and the original channels,
child bindings and registered endpoints. It does not write `recover`, `start`
or `stop`, because a `crashed` or `offline` state can follow a partially
completed kernel teardown. If automatic restoration remains incomplete, the
test fails and reports that reset/recovery must be handled outside the test.
Each cleanup attempt, including a deferred restoration, is its own kernel log
window judged for the remoteproc driver set.

## Budget and dispatch

`--timeout` bounds readiness, baseline stabilization, injection and the
recovery observation for each instance and round. Allow approximately
`instances * timeout * (3 * rounds + 2)` seconds plus diagnostics. Coredump
collection can increase recovery time and memory consumption.

This suite is destructive. Run it only on an isolated DUT with no competing
lifecycle manager or active clients, booted fresh, and schedule nothing after
it on the same boot that requires untouched DSPs. On some boards an ADSP crash
resets the SoC; that is a product defect to report, not a test result.

Public implementation references:

- [Remoteproc debugfs trigger](https://github.com/qualcomm-linux/kernel/blob/17bbb4b37bbc4fc5827b4667445a0c43967c0f48/drivers/remoteproc/remoteproc_debugfs.c)
- [Remoteproc crash handler and recovery](https://github.com/qualcomm-linux/kernel/blob/17bbb4b37bbc4fc5827b4667445a0c43967c0f48/drivers/remoteproc/remoteproc_core.c)
- [Qualcomm watchdog/fatal interrupt handling](https://github.com/qualcomm-linux/kernel/blob/17bbb4b37bbc4fc5827b4667445a0c43967c0f48/drivers/remoteproc/qcom_q6v5.c)

PASS requires executed functional evidence. Logs are under
`./results/Remoteproc_Crash_Recovery_Validation/run-*`, each invocation starts
fresh. The result file is `./Remoteproc_Crash_Recovery_Validation.res`.

Yocto parameters:

| Parameter | Default | CLI option |
| --- | --- | --- |
| `TIMEOUT` | `30` | `--timeout` |
| `EXERCISE` | `1` | `--exercise` |
| `SUBSYSTEM` | `dsp` | `--subsystem` |
| `ROUNDS` | `1` | `--rounds` |
| `PROCESSORS` | `null` | `--processors` |
| `STABLE_SECONDS` | `null`, runner default `2` | `--stable-seconds` |

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
