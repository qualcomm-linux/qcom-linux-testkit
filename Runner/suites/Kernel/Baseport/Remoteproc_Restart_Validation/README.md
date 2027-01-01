# Remoteproc_Restart_Validation

Repeated remoteproc stop/start with RPMsg and descendant driver/endpoint
restoration. Injected crash recovery is a separate suite,
`Remoteproc_Crash_Recovery_Validation`.

Uses runtime discovery on Yocto, Debian, Ubuntu and CentOS, including fixed-tool ramdisks. Yocto uses the image-provided tools. On Debian, Ubuntu and CentOS a missing required command is installed through the shared package provider (`Runner/config/pkg_command_map.conf`); a command that is still missing produces SKIP. Missing test assets produce SKIP.

| Option | Default |
|---|---|
| `--timeout` | `60` |
| `--exercise` | `0` |
| `--processors` | `auto` |
| `--subsystem` | unset |
| `--rounds` | `3` |
| `--stable-seconds` | `2` |

Direct runs use CLI options, Yocto profiles expose each option as a named parameter.
Direct invocation remains passive unless `--exercise 1` and a subsystem or
explicit processor selection are provided.

The Yocto YAML variants explicitly enable restart, with `TIMEOUT=30` seconds
and `ROUNDS=1`. Each profile exposes named parameters. Optional `STABLE_SECONDS` defaults to `null`, using runner defaults. Optional `PROCESSORS` defaults to `null`, preserving runtime DSP discovery. Choose the default-all YAML or the subsystem
YAMLs in a plan, using both repeats coverage of the same instances.

| YAML | Runtime selection |
|---|---|
| `Remoteproc_Restart_Validation.yaml` | All positively identified DSP families |
| `Remoteproc_Restart_ADSP.yaml` | All ADSP instances |
| `Remoteproc_Restart_CDSP.yaml` | All CDSP instances |
| `Remoteproc_Restart_GPDSP.yaml` | All GPDSP instances |

All variants use this runner and publish `Remoteproc_Restart_Validation.res`
under their separate LAVA definition names. Existing plans are unchanged.

Run from this suite directory:

```sh
./run.sh
./run.sh --exercise 1 --subsystem dsp --rounds 1 --timeout 30
./run.sh --exercise 1 --subsystem adsp --rounds 1 --timeout 30 --stable-seconds 2
./run.sh --exercise 1 --subsystem cdsp
./run.sh --exercise 1 --subsystem gpdsp --rounds 2 --timeout 30
./run.sh --exercise 1 --processors adsp,cdsp --rounds 3 --timeout 60
./run.sh --exercise 1 --subsystem dsp --processors adsp --rounds 1
```

Requires `--exercise 1` and either `--subsystem` or explicit `--processors`.
Choose only processors whose lifecycle the test is permitted to change, with
no competing client or lifecycle manager. Explicit processor names or stable
owner IDs override subsystem selection, regardless of argument order.
The examples use illustrative runtime identities, discover actual names and
owners from the logged sysfs inventory before supplying an explicit selection.

Automatic selection resolves DT symlinks, checks enabled ancestors, identifies
DSP processor compatible tokens and requires matching registered remoteprocs
and bound drivers. DSP memory/client nodes, modem/WiFi identities and ambiguous
compatible identities are excluded or rejected. A cooling provider beneath a
DSP is auxiliary DT hardware and is not required to register another remoteproc.
Compatible tokens identifying a cooling or thermal role are excluded even when
`#cooling-cells` is on a grandchild instead. Discovery logs the auxiliary
compatible and DT node. Other resource-free cooling providers identifying their
ancestor DSP family are also excluded. Nodes with an explicit PAS/PIL/remoteproc
compatible identity or
their own register, firmware memory or firmware-name property remain eligible,
including nested processors and processors exposing their own cooling controls.
Missing registration or binding of those processor owners still fails. Compatible
strings are classified individually so client fallbacks cannot invent a family.
Family selection includes all
instances, including numbered instances. `--subsystem dsp` also discovers other
DSP families described by compatible processor identities, without a SoC table.
An additional family can be selected directly as `--subsystem <family>dsp`.
Unrecognized DT bindings are not guessed, use a verified explicit runtime
identity when automatic classification cannot establish eligibility.

Absent optional subsystem hardware SKIPs. Enabled matching DT with a missing
registration or driver FAILs before any processor is changed. Externally owned
`attached`/`detached` processors SKIP Linux lifecycle exercise. All other
selected processors must be running, or reach running within `--timeout`
passively. No processor is started merely to make readiness pass. A crash
retained in the kernel log since boot, for example a deliberate injection by an
earlier suite, is not judged, the baseline window below fails a crash that
happens during this run. Unreadable/wrong states, ambiguous explicit names or
unwritable lifecycle controls FAIL.

Before each round, the test passively requires an unchanged running inventory
for `--stable-seconds` within `--timeout`. First-observed channels and child
bindings remain required while later registrations are collected into the
verified stable baseline. New terminal faults during this wait abort before
mutation. After stop, the test requires offline state and no owned RPMsg
channels for the same interval before starting. Static descendant drivers can
remain bound while offline. No services are stopped and no reset/retry is used
to turn a functional failure into PASS.

The default stability interval is two seconds, use `--stable-seconds 0` to
disable this additional interval. Values must not exceed `--timeout`.
Inventory changes reset the interval within the existing deadline. This guards
observable registration and teardown races, it does not prove that firmware
commands are healthy or repair DSP memory-map/PCM initialization failures.

Each round validates offline/running transitions, removal and restoration of
RPMsg channel names/counts/drivers, descendant device bindings and registered device
endpoints, plus new captured kernel fault evidence. Descendants are discovered
under the resolved processor owner. Regenerated virtio transport numbers are
normalized while endpoint names, drivers and duplicate counts remain significant.
Optional unbound children are not invented as required endpoints.

After start, the test observes recovery for the full `--timeout` window even
when RPMsg channels return immediately. This covers asynchronous child probing
that can fail after the transport driver binds. Inventories that change during
probing are retried within the same deadline, their availability is logged.
The processor must remain running, RPMsg channels must match their baseline,
and all baseline child bindings/registered endpoints must return with a stable
inventory for the requested interval at the deadline.
Additional child registrations are allowed. Lost baseline bindings/registered
endpoints fail, an empty child baseline skips only that assertion.
Machine sound cards outside the processor owner and
audio signal correctness remain the audio suites' responsibility.

Kernel log windows start at a kmsg mark written by this suite
(kernel_log_mark): one for the baseline stabilization and one for each
stop/start round. A crash or fatal-error report of the selected processor, or
a fault block attributed to the remoteproc, PAS/Q6V5, GLINK/RPMsg, QRTR/QMI,
PDR, APR/GPR or FastRPC drivers (remoteproc_fault_modules), FAILs. Fault blocks
of drivers the test does not exercise are logged as warnings, they do not fail
the restart. Each window is saved as `<label>.kernel.log` with `.faults` and
`.other` files. An unreadable kernel log SKIPs only the fault verdict.

The round window is also checked for terminal child probe, registration
and PCM-creation errors attributed to the selected owner or observed descendants.
These failures remain FAIL even when the endpoints later recover. Standalone
command-timeout diagnostics and normal deferred probes are retained separately,
their keywords alone do not establish a failed functional operation. Errors
from explicitly identified sibling devices do not become child faults
for the selected processor. The console prints this scan with its rules, the
counted lines tagged `terminal:<rule>`, the diagnostics tagged
`diagnostic:<rule>` and a summary (`KERNEL-SCAN`), and the FAIL names the
first terminal line.

Generic firmware lookup warnings alone do not fail a successfully completed
restart. Failed stop/start, channel loss and confirmed crashes still FAIL.
Empty baseline RPMsg inventory skips only channel restoration coverage. Cleanup
restores running state only for processors changed by this test and verifies
the original channels, descendant bindings and registered endpoints.
Healthy unchanged cleanup returns immediately, it does not repeat the observation window or reset
processors. The ownership record is created before the first state-changing
operation, after both baselines exist. Per-round artifacts include
`*.children-before`, `*.children-after`, `*.recovery.log`, `*.child-errors.log`
and `*.child-diagnostics.log`, `*-baseline.recovery.log` and `*.quiescence.log`. Recovery transitions and fault evidence are also
printed to stdout.

Each round also prints the FastRPC client processes (`FASTRPC-CLIENTS-BEFORE`
and `-AFTER`, PID and name, from `*.fastrpc-before` and `*.fastrpc-after`) and
names the clients that kept their PID, which reconnected inside the same process
after the restart. This is evidence only and does not change the verdict.

`--timeout` bounds each lifecycle command, readiness, baseline stabilization,
offline quiescence and combined child/channel recovery wait, it is not the entire suite budget.
A stop or start spends up to `--timeout` on the state write and again on the
state wait, so its bounded child gets twice `--timeout` plus 5 seconds. A stop
that leaves the processor running then always prints why before the bound
fires. Allow approximately
`instances * timeout * (7 * rounds + 3)` seconds plus diagnostics and command
cleanup overhead for worst-case execution and restoration. For five instances
at YAML defaults this is approximately 25 minutes before overhead.
Before the first step the suite seeds the wall clock (`ensure_reasonable_clock`)
and waits up to `TIME_SYNC_WAIT` seconds (default 20) for a running time sync,
so the log timestamps match the job.

A stop the kernel accepts but that leaves the processor `running` means another
user still holds it: the kernel only stops a remote processor when its last
power reference is released (`rproc_shutdown`). A `start` written while the
processor was already running or still booting adds such a reference. The
suite then prints the udev rule lines that assign a remoteproc state, for
example a rule that writes `start` at the remoteproc `add` event while the
kernel auto-boot is still running. That case is a FAIL: the suite never
writes `stop` twice to reach offline. Direct CLI
defaults remain 60 seconds and three rounds. For example,
`./run.sh --exercise 1 --subsystem dsp --rounds 1 --timeout 30` observes each
selected DSP's recovery for 30 seconds before the final kernel window check.
The per-subsystem YAMLs use the same procedure and timeout defaults.

Run only on an isolated DUT with no competing lifecycle manager or active
clients. All four profiles expose `STABLE_SECONDS`, leave it unset to use two
seconds or provide an explicit value.

Open Boot Stack's `remoteproc-restart` covers orderly restart. Its
`alsa-dsp-restart` additionally checks playback before/after idle and busy
injection, recreated sound-card controls and bounded interrupted-stream exit.
This suite validates generic DSP recovery and registered endpoints. It does not
claim those audio-stream or signal assertions, which require audio route and
workload validation.

Public implementation references:

- [Remoteproc core](https://github.com/qualcomm-linux/kernel/blob/17bbb4b37bbc4fc5827b4667445a0c43967c0f48/drivers/remoteproc/remoteproc_core.c)
- [Open Boot Stack audio-DSP restart](https://github.com/EmbeddedAndroid/test-definitions/blob/81c6b8ef967cf0ee412e860abeeca28e0696745a/automated/linux/alsa-dsp-restart/alsa-dsp-restart.sh)

PASS requires executed functional evidence. Missing optional utilities, hardware or assets produce an actionable SKIP. Malformed options, failed applicable operations, missing completion evidence, mismatched results or failed state restoration produce FAIL. Logs and temporary files are under `./results/Remoteproc_Restart_Validation/run-*`, each invocation starts fresh. The shared result file is `./Remoteproc_Restart_Validation.res`. Kernel log windows and their fault files are retained when available.

Reference: [Open Boot Stack scripts](https://github.com/EmbeddedAndroid/test-definitions/tree/ddad80e29f576d8ae95bbea6b209c3c3449bbd87/automated/linux). Source analysis is not DUT validation. State-changing tests require isolated hardware with no competing lifecycle/policy manager.


Yocto parameters:

| Parameter | Default | CLI option |
| --- | --- | --- |
| `TIMEOUT` | `30` | `--timeout` |
| `EXERCISE` | `1` | `--exercise` |
| `SUBSYSTEM` | `dsp`, or the selected profile's `adsp`/`cdsp`/`gpdsp` | `--subsystem` |
| `ROUNDS` | `1` | `--rounds` |
| `PROCESSORS` | `null` | `--processors` |
| `STABLE_SECONDS` | `null`, runner default `2` | `--stable-seconds` |

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

## Image applicability

Traced at meta-qcom 57fe715f and meta-qcom-distro 6e214da. Every image runs
the linux-qcom 6.18 kernel (`recipes-kernel/linux/linux-qcom_6.18.bb`, SRCREV
76cf458b). It is configured from `defconfig`, `kernel/configs/hardening.config`,
`arch/arm64/configs/prune.config` and `arch/arm64/configs/qcom.config`. Two
builds add fragments:

- debug (`ci/debug.yml`, `DEBUG_BUILD = "1"`): `kernel/configs/debug.config`
  and `arch/arm64/configs/qcom_debug.config`;
- RT (`linux-qcom-rt_6.18.bb`): `arch/arm64/configs/rt.config`.

The base image is `qcom-multimedia-image`. The overlay image is
`qcom-multimedia-proprietary-image`, which does `require
qcom-multimedia-image.bb`, so userspace is the same on both. The distro sets
`INIT_MANAGER = "systemd"` in `conf/distro/include/qcom-base.inc`.

| Image | Verdict | Packaging |
|---|---|---|
| base | runs | `CONFIG_REMOTEPROC=y`, `CONFIG_QCOM_Q6V5_PAS=m`, `CONFIG_QCOM_Q6V5_ADSP=m`, `CONFIG_QCOM_Q6V5_MSS=m`, `CONFIG_RPMSG_QCOM_GLINK_SMEM=m`, `CONFIG_DEBUG_FS=y` (`defconfig`); DSP firmware comes from the machine firmware packages |
| overlay | runs | as base |
| debug | runs | as base |
| RT | runs | as base |
