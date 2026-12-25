# Remoteproc_Lifecycle_Validation

Runtime remoteproc states held through an observation window with no crash
or remoteproc kernel fault, optionally with no crash retained since boot.

Uses runtime discovery and image-provided tools on Yocto, Debian, Ubuntu and CentOS, including fixed-tool ramdisks. Missing optional tools or test assets produce SKIP. No packages are installed at runtime.

| Option | Default |
|---|---|
| `--timeout` | `60` |
| `--processors` | `auto` |
| `--observe-seconds` | `10`, at most `--timeout` |
| `--boot-history` | `0` |

Direct runs use the CLI options below. Yocto YAML exposes each option as a named parameter. Optional parameters default to `null` and are omitted, preserving runtime discovery and runner defaults.

Run from this suite directory:

```sh
./run.sh
./run.sh --processors adsp,cdsp
./run.sh --observe-seconds 30
./run.sh --boot-history 1
```

Auto-discovery records running/attached instances and skips offline instances with unconfirmed lifecycle ownership. `--processors` requires every selected runtime name or stable owner ID to be registered and running/attached. Duplicate names select all matching instances, stable owner IDs select an individual instance.

The suite then observes every selected instance for `--observe-seconds`. A state change during the window FAILs. The kernel log window starts at this suite's own kmsg mark (kernel_log_mark). A crash or fatal-error report of a selected instance, or a fault block attributed to the remoteproc, PAS/Q6V5, GLINK/RPMsg, QRTR/QMI, PDR, APR/GPR or FastRPC drivers, FAILs. Fault blocks of other drivers are logged as warnings only. A deliberate crash injected by an earlier suite in the same boot, or a manual SSR before the run, is therefore not judged.

`--boot-history 1` also FAILs any crash report of a selected instance retained since boot, including recovered crashes. Use it only on a fresh boot, before any suite that injects a crash. A readable current ring buffer cannot prove history that has already been overwritten.

PASS requires executed functional evidence. Missing optional utilities, hardware or assets produce an actionable SKIP. Malformed options, failed applicable operations, missing completion evidence, mismatched results or failed state restoration produce FAIL. Logs and temporary files are under `./results/Remoteproc_Lifecycle_Validation/run-*`, each invocation starts fresh. The shared result file is `./Remoteproc_Lifecycle_Validation.res`. Kernel snapshots and errors are retained when available.

Reference: [Open Boot Stack scripts](https://github.com/EmbeddedAndroid/test-definitions/tree/ddad80e29f576d8ae95bbea6b209c3c3449bbd87/automated/linux). Source analysis is not DUT validation. State-changing tests require isolated hardware with no competing lifecycle/policy manager.


Yocto parameters:

| Parameter | Default | CLI option |
| --- | --- | --- |
| `TIMEOUT` | `60` | `--timeout` |
| `PROCESSORS` | `null` | `--processors` |
| `OBSERVE_SECONDS` | `null`, runner default `10` | `--observe-seconds` |
| `BOOT_HISTORY` | `null`, runner default `0` | `--boot-history` |

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
