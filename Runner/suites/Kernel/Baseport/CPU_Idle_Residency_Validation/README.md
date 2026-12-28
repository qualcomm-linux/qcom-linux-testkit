# CPU_Idle_Residency_Validation

Measure actual idle residency across online CPUs without changing idle policy.

Yocto uses image-provided tools. Debian, Ubuntu and CentOS may recover missing
mapped commands through the shared package provider, respecting privilege and
image-only/recovery opt-outs. Custom assets still need provisioning.
Missing optional evidence produces SKIP, an observed
mismatch or malformed evidence produces FAIL. Logs are retained under
`results/CPU_Idle_Residency_Validation/run-*` and the result is `CPU_Idle_Residency_Validation.res` in the working directory.

Run `./run.sh --help` for options. Supply expected values from the build or job,
never derive them from the running target being checked.

| Option | Default | Purpose |
| --- | --- | --- |
| `--seconds` | `10` | Read-only observation interval in seconds |
| `--min-percent` | `unset` | Optional minimum scheduler idle percentage per CPU from `/proc/stat` |

Measures completed idle-state time and records entry/rejection deltas for
every discovered state. A CPU passes only with observed residency in an enabled
state. Unused states and rejected entries alone do not prove a software fault.
No observed residency skips unless `--min-percent` supplies an explicit target
requirement, then missing that requirement fails. Completed cpuidle episodes
can cross snapshot boundaries, so their microsecond deltas are printed as
accounted time, not divided by the observation duration to claim utilization.

The separately reported `scheduler_idle_percent` uses the per-CPU idle delta
divided by the first eight `/proc/stat` CPU accounting deltas. It excludes
iowait from idle and does not count guest time twice. `--min-percent` now gates
this metric, not the old boundary-biased cpuidle/wall-time ratio. Review any
existing thresholds when migrating. Positive cpuidle residency is still required,
scheduler idle alone cannot pass a CPU. Missing or unstable accounting skips an
explicit percentage requirement, while independent cpuidle progress is still
checked. Kernel faults and cpuidle counter regression remain failures.

Both snapshots are collected before console replay, with kernel-health checks
outside the measurement window. Raw CPU accounting and state counters are
retained and printed alongside the verdicts. Do not suspend during observation.

Run on a quiet target. The suite does not disable states, change governors or
offline CPUs. Counter regression and kernel faults fail. Concurrent topology or
idle-policy changes skip as an invalid observation. This extends coverage beyond
the existing idle-attribute/monotonic-counter validation and does not claim that
every state or the deepest state was exercised.

All online CPUs are discovered dynamically, including sparse CPU IDs. Missing
state counters or kernel-health evidence do not prevent other read-only checks.
Partial coverage is reported as SKIP overall unless a genuine failure is found,
and stdout shows topology, captured counters and per-CPU results.

An early rejected PSCI PC-mode request is retained as a firmware warning only
when the captured log proves OSI support followed by successful OSI domain
initialization, and the active idle driver is PSCI. This does not certify PC-mode
support. Residency must still advance to pass. Other mode errors and applicable
kernel faults remain failures. Raw snapshots and scanner candidates are retained
alongside `idle_warnings.log`, `idle_errors.log` and `idle_driver.log`.


Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
