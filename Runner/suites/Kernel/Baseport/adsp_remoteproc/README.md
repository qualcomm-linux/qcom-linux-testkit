# adsp_remoteproc

Validates every runtime ADSP remoteproc discovered by the existing DT and
firmware helpers. Requires image-provided tools, works without systemd and does
not install packages. Existing applicability and optional RPMsg checks are retained.
Without an ADSP remoteproc, the test only skips when a scan of the runtime DT
finds no enabled ADSP, and fails when the DT could not be scanned.

```sh
cd Runner/suites/Kernel/Baseport/adsp_remoteproc
./run.sh
./run.sh --boot-to 30 --poll-i 1
./run.sh --boot-to 0
```

`--boot-to` sets a passive deadline per discovered instance, default 10 seconds.
Zero requests an immediate state check. `--poll-i` defaults to 1 second and must
be positive. `--boot-to` uses whole decimal seconds without leading zeros, at most
86400. Fractional polling intervals supported by the image's `sleep` are retained. Sleep is capped at the remaining deadline.
Discovery state is refreshed
from sysfs, and a crash observed during discovery or polling remains a failure.

An initially running processor passes immediately when no correlated crash
evidence is found. Offline-to-running without crash evidence is logged as
`startup-delay`. `crash-recovered` remains FAIL, as do a deadline expiry, unreadable
state or confirmed fatal kernel messages. Kernel messages are matched using the
runtime remoteproc ID and controller derived from sysfs. Unrelated sibling errors
do not fail this instance. Missing kernel-log access is warned explicitly, a
state-based PASS does not certify that inaccessible boot history was crash-free.

Diagnostics are retained under the invocation CWD in
`results/adsp_remoteproc/run-*/<remoteproc-id>/boot/`: `readiness.log`,
`fatal_errors.log`, kernel snapshots/access logs and optional `trace.log`.
Initial state, transitions, elapsed seconds, final state and classification are
printed to the console. The suite result remains `adsp_remoteproc.res` in this directory.

The passive check never writes start/stop. Existing restart checks remain
explicitly selected by `--ssr`, with `--stop-to` and `--start-to` retaining their
10-second defaults and existing environment overrides. These restart timeouts do
not set the boot deadline. SSR can disturb dependent workloads and should run
only on a suitable validation setup.

```sh
./run.sh --boot-to 30 --ssr --stop-to 10 --start-to 20
```

`SSR=1` in the environment selects SSR like `--ssr`, so a LAVA job can enable it
through the definition parameters.

`--ssr-cycles N`, or `SSR_CYCLES=N`, repeats the stop/start N times per
instance, default 1, at most 1000, and stops at the first failed cycle. Each
cycle waits `--pre-stop-delay` before stopping. A multi-cycle run keeps the
artifacts of each cycle under `<remoteproc-id>/cycle<N>/`.

```sh
./run.sh --ssr --ssr-cycles 10 --pre-stop-delay 0
```

After each restart, the kernel log is also checked for faults that no driver
tags with the instance name and that a stop or a recovery can cause elsewhere:
oopses, BUG and WARNING splats, lockups, RCU stalls, lockdep and refcount
reports, KASAN reports, SErrors, SMMU context faults and DSP-reported NoC
errors. Any of these logged since the snapshot taken before the stop fails the
cycle, with the lines in `kernel_faults.log`, which are replayed on the console
with LAVA protocol records escaped. The check needs a readable kernel log with
printk timestamps that still holds the end of the snapshot taken before the
stop. Without these, the check is unavailable, and that also fails the cycle.

Each cycle is recorded as a result of its own, with the stop and start times of
a passing cycle, or the step that failed.

ADSP also retains `--pre-stop-delay` (30 seconds) and
`--fatal-on-unsuspended` for explicit SSR. These do not delay passive boot checks.
`--pre-stop-delay` uses whole decimal seconds without leading zeros, at most
86400, and `FATAL_ON_UNSUSPENDED` in the environment must be 0 or 1.

The LAVA definition passes each of its parameters on to `run.sh`.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

The optional RPMsg subcheck requires an image-provided echo client and a known
service. Set `RPMSG_ECHO_CLIENT` and `RPMSG_ECHO_SERVICE` only for the protocol
implemented by that client. It receives one argument, the discovered endpoint
device owned by the selected DSP, and must return failure when echo validation
fails. Missing optional assets skip that subcheck, no arbitrary data is sent to
unknown channels. For example:

```sh
RPMSG_ECHO_CLIENT=/opt/tests/rpmsg-echo RPMSG_ECHO_SERVICE=echo ./run.sh
```

Explicit SSR writes use bounded stop/start operations and restore only the
instance stopped by the test. Restoration failure affects the final verdict.
Captured fatal blocks remain failures after recovery. Explicit sibling instance
faults are excluded, unassigned remoteproc driver faults remain visible.
