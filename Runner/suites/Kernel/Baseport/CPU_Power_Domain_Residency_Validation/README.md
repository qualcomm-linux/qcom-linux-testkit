# CPU_Power_Domain_Residency_Validation

Measure idle residency of runtime-discovered CPU power domains and their parents.

Yocto uses image-provided tools. Debian, Ubuntu and CentOS may recover missing
mapped commands through the shared package provider, respecting privilege and
image-only/recovery opt-outs. Custom assets still need provisioning.
Missing optional evidence produces SKIP, an observed
mismatch or malformed evidence produces FAIL. Logs are retained under
`results/CPU_Power_Domain_Residency_Validation/run-*` and the result is `CPU_Power_Domain_Residency_Validation.res` in the working directory.

Run `./run.sh --help` for options. Supply expected values from the build or job,
never derive them from the running target being checked.

| Option | Default | Purpose |
| --- | --- | --- |
| `--seconds` | `30` | Initial read-only observation interval in seconds |
| `--settle-seconds` | `2` | Quiet delay before the baseline, zero disables it |
| `--poll-seconds` | `30` | Quiet interval between additional samples |
| `--max-seconds` | Same as `--seconds` | Observation budget, a larger value enables bounded polling |
| `--domain-root` | `unset` | Optional pm_genpd directory, otherwise the mounted debugfs |
| `--min-percent` | `unset` | Optional required aggregate idle-residency percentage per domain |

Uses the CPU device links and parent-domain topology in existing `pm_genpd`
debugfs. No debugfs mount, governor change or power-domain write is performed.
`total_idle_time` proves time spent powered down, state entries and rejections
are retained as diagnostics. Missing interfaces skip, counter regression or
kernel faults fail.

Use a quiet target. No observed residency skips by default, or fails an explicit
`--min-percent` requirement. A domain can remain off across the interval without
a new entry, which is valid residency. This measures generic-domain accounting,
it is not a measurement of physical rail power or firmware acceptance.

The default window is 30 seconds after a two-second settling delay. Counter
dumps and per-sample kernel-health output are retained during acquisition and replayed to stdout after all
snapshots, reducing console activity while counters are being sampled. This
does not guarantee a quiescent system, background services and the sampling
process itself still run. The test does not stop services, flush filesystems,
change CPU affinity, disable tracing or alter idle policy to force a pass.
Existing explicit `--seconds` values still override the default. In LAVA,
use `OBSERVE_SECONDS` and `SETTLE_SECONDS` to select the corresponding CLI values.
The supplied LAVA YAML selects a 60-second initial observation, five-second
settling delay, 30-second polling interval and 300-second observation budget.
`POLL_SECONDS` and `MAX_SECONDS` select the new CLI controls. Direct invocation
without `--max-seconds` retains a single observation. Allow additional LAVA
timeout for discovery, counter capture and final diagnostics.

Polling keeps the original baseline and stops when all readable discovered
domains and ancestors show residency, or satisfy the explicit minimum. It checks
adjacent samples too, any counter regression, kernel fault or topology change
ends polling without discarding that evidence. The deadline includes sampling
and comparison time, the final wait is shortened to the remaining budget. A
finite sample limit also prevents endless retries if the observation clock stalls.
The last capture and diagnostic output may finish after the observation deadline.
No board-specific timing, CPU count or domain-name list is used. New boards using
the same kernel interfaces are discovered automatically, changed or unavailable
interfaces are reported rather than assumed to pass.

Stdout includes per-state entry and rejection deltas. Optional `status` and
`idle_states_desc` diagnostics are read after sampling and are not simultaneous
with the measured counters. Missing optional diagnostics do not change the
verdict. Domains with no residency are listed together in `no-residency.list`.
No CPU, cluster or higher parent is silently excluded from the verdict.

Before settling and immediately after sampling, the suite records discovered
attachments with their sysfs paths, drivers, runtime-PM state and exposed QoS
settings. CPU idle policy, `/proc/stat`, interrupt counters and load are retained
too. Runtime-PM context and CPU activity are printed on PASS and SKIP. These are
read-only diagnostic snapshots, not proof that an active device caused the
whole interval to remain busy. Missing optional diagnostics do not prevent
counter validation. Full raw evidence remains under the run directory on the
target, it is not automatically uploaded as a separate LAVA artifact archive.

For bounded polling, use `./run.sh --seconds 60 --settle-seconds 5 --poll-seconds 30 --max-seconds 300`
on an otherwise quiet target. If the same domains still show zero residency,
inspect enabled CPU idle states, PM QoS constraints and activity of the attached
devices shown in stdout. Repeatedly unchanged counters need investigation,
not unbounded retries or resetting the baseline until one sample passes. At the
deadline, zero residency remains SKIP, an unmet explicit minimum remains FAIL,
and timing-uncertain minimum coverage remains SKIP. A rejection delta is diagnostic,
not by itself proof of a firmware fault. Keep the exact build, kernel, firmware,
parameters and both counter snapshots when comparing another test's results.

Each domain counter is timed individually. Stdout includes the counter delta,
elapsed-time bounds and a conservative lower-bound residency percentage, allowing
for read latency and kernel timestamp/counter rounding. Impossible counter
increases fail rather than being capped at 100%. An explicit `--min-percent`
inside the measurement uncertainty reports SKIP, use a longer `--seconds`
interval to narrow that uncertainty. Do not suspend the target during sampling,
uptime includes suspend time while domain accounting uses monotonic time.

Unavailable accounting on one domain does not prevent other discovered CPU
domains and parents from being checked. Missing kernel-health evidence also
leaves read-only counter checks enabled. Partial coverage is reported as SKIP
overall unless a genuine failure is found. Captured counters and exclusions
are printed to stdout.

An early rejected PSCI PC-mode request is retained as a firmware warning only
when the captured log proves OSI support followed by successful OSI domain
initialization, and the active idle driver is PSCI. This does not certify PC-mode
support. Residency must still advance to pass. Other mode errors and applicable
kernel faults remain failures. Raw snapshots and scanner candidates are retained
alongside `idle_warnings.log`, `idle_errors.log` and `idle_driver.log`.


Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
