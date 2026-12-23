# CPUFreq_Transition_Latency_KPI

KPI suite for the CPU frequency driver. For every CPUFreq policy it requests
a sequence of table frequencies and measures, per
request, the time from the request write until the policy reports the
target. Whether `cpufreq_stats` counted those transitions is a separate
objective, covered by `Kernel/Baseport/CPUFreq_Stats_Accounting`.

```sh
cd Runner/suites/Kernel/KPI/CPUFreq_Transition_Latency_KPI
./run.sh [--policies "policy0 policy4"] [--iterations N] [--method auto|setspeed|minmax]
         [--ceiling-us N] [--timeout-ms N] [--dwell-ms N] [--max-runtime S]
cat CPUFreq_Transition_Latency_KPI.res
```

## What is measured

- **Request method.**
  - `setspeed`: the `userspace` governor is selected and `scaling_setspeed`
    is written. The store calls `__cpufreq_driver_target()` synchronously,
    so the request is applied when the write returns.
  - `minmax`: the `performance` governor is selected, and
    `scaling_min_freq` and `scaling_max_freq` are both pinned to the target,
    the larger limit first when raising so that min never exceeds max. The
    kernel applies limits through `freq_qos` and a queued policy update
    (`handle_update()`), in which the performance governor sets
    `policy->max`, so the time includes that work item. schedutil is not
    kept for this: with fast switching (`qcom-cpufreq-hw`), `sugov_limits()`
    only marks the limits changed, and they take effect at the next
    scheduler event on a policy CPU, which would time an idle wakeup.
  - `auto` (default): `setspeed` when the userspace governor is available,
    else `minmax` when the performance governor is, so a policy without
    userspace is still measured. A policy with neither is a SKIP.
- **Targets.** The table frequencies within the current scaling limits
  (`scaling_available_frequencies`, else `cpuinfo_min/max_freq`). Each
  iteration requests the extreme pair (lowest to highest and back), adjacent
  pairs at the bottom, middle and top of the table, then returns to the
  bottom: about 11 requests per iteration.
- **Reported frequency.** `cpuinfo_cur_freq` when it is readable, else
  `scaling_cur_freq`. The bundled `Runner/utils/cpufreq_kpi_client.py`
  writes the request and polls the attribute in one process on
  `CLOCK_MONOTONIC`, without sleeping, until it is within 1 MHz of the target
  (the tolerance `cpufreq_verify_current_freq()` uses), at most
  `--timeout-ms`. For `qcom-cpufreq-hw` with LMh the tolerance is one XO
  step, 19.2 MHz: `qcom_lmh_get_throttle_freq()` reports the vote as
  `lval * xo_rate`, while a LUT row sourced from the alternate clock
  (`src` 0, `cpu_hw_rate`, such as 300000 kHz) is no multiple of it and reads
  288000 kHz. The client keeps the tolerance below half the smallest gap
  between table frequencies, so a neighbour is never taken for the target.
- **Poller placement.** A `measured=hw_vote` policy is polled from one of
  its own online CPUs. The hardware or firmware applies and reports a vote
  for an active frequency domain: with every CPU of the policy idle, the
  `qcom-cpufreq-hw` domain state and an SCMI level can wait for the next
  wakeup of a policy CPU, so the time would be the idle wakeup (about 4 ms
  steps at HZ=250, and up to 79 ms on shikra-evk policy3 in the first LAVA
  run) rather than the transition. The busy poll keeps the domain active.
  The request does not depend on that load: `scaling_setspeed`, or limits
  pinned to one frequency, leave the governor nothing to choose. A
  `measured=request_path` policy is polled from a CPU outside the policy
  when one is online.
- **KPIs.** Median, p90 (nearest rank) and max in us per policy and
  direction, and per step class (extreme, adjacent, other) for reference.
  Every `[KPI]` line and `transition_latency_kpi.tsv` row names the source
  attribute and what it measured (`source=`, `measured=`).
  The first request, which moves from the governor's frequency, is a warm-up
  and is not counted. `cpuinfo_transition_latency` is printed as context
  only.

## measured=hw_vote or measured=request_path

Every KPI and result line says what the latency covers, as decided from the
driver source:

- `measured=hw_vote`: `qcom-cpufreq-hw` with a Limits Management (LMh)
  interrupt (`dcvsh-irq-<cpu>` in `/proc/interrupts`), whose `->get()`, and
  so `cpuinfo_cur_freq`, reads the hardware's current vote; or another
  driver's `->get()`, such as the clock rate or the SCMI performance level.
  The latency includes the hardware or firmware response.
- `measured=request_path`: `qcom-cpufreq-hw` without LMh, whose `->get()`
  reads the requested perf-state index back, or `scaling_cur_freq`, the
  core's `policy->cur` set when the transition notifier completes. The
  latency is the request path: sysfs write, LUT index write and, with an
  OPP table, the interconnect bandwidth vote.

`qcom-cpufreq-hw` never sets `cpuinfo.transition_latency`, so it reads 0 and
schedutil falls back to a 1000 us rate limit. The log names the driver of
each policy that declares none.

## LMh throttling and caps

A request whose target is not reported within `--timeout-ms` is a failure
unless one of these explains it, from what the client reads after a short
settle:

- **Capped**: `scaling_max_freq` reads below the target and
  `scaling_cur_freq` reads that cap. A freq QoS or cooling-device limit
  holds the policy below the target, not LMh. Capped requests
  are listed with the cap evidence (`scaling_max_freq`, the `cpufreq-cpuN`
  cooling states, boost).
- **LMh throttled**, only on a `measured=hw_vote` policy with LMh, and only
  with LMh evidence for that policy: its `dcvsh-irq-<cpu>` count advanced
  during the policy's run, or the vote was already below `policy->cur` at
  the baseline. The request must still be in place (`scaling_setspeed`, or
  `scaling_min_freq` for `minmax`, reads the target), `scaling_cur_freq`
  (`policy->cur`) must read the target, and the vote must read below it.

A source that reads at least the reach tolerance **above** a request that
is still in place, while `scaling_cur_freq` (`policy->cur`) reads the
target, is neither: it is a FAIL labelled "source above request", with the
driver path that the source reads (for `qcom-cpufreq-hw`,
`qcom_lmh_get_throttle_freq()` and `reg_current_vote` with LMh, or the LUT
entry of `reg_perf_state` without it).

Throttled and capped requests are left out of the KPIs. Without LMh
evidence, a vote that never reaches an applied request fails, so hardware
that does not follow its requests cannot pass as throttled. A direction (up
or down) left without any measured transition is never a PASS: it is a SKIP
when every request there was throttled or capped, and a FAIL otherwise.

## Defaults

| Option | YAML | Default | Notes |
| --- | --- | --- | --- |
| `--policies` | `CPUFREQ_POLICIES` | every policy | must exist when given |
| `--iterations` | `TRANSITION_ITERATIONS` | 5 | 1 to 50 |
| `--method` | `TRANSITION_METHOD` | auto | setspeed needs the userspace governor |
| `--ceiling-us` | `TRANSITION_CEILING_US` | 20000 | judged on the worst transition |
| `--timeout-ms` | `TRANSITION_TIMEOUT_MS` | 500 | per request |
| `--dwell-ms` | `TRANSITION_DWELL_MS` | 20 | time held at each target |
| `--max-runtime` | `TRANSITION_MAX_RUNTIME_S` | 300 | whole run |

The 20 ms ceiling comes from the first LAVA run (meta-qcom-main base), which
polled from outside the policy. On the boards that passed, the worst
transition per direction was 0.1 to 7.9 ms (kaanapali-mtp 0.5 ms,
iq-x7181-evk 0.1 ms, glymur-crd policy0 0.2 ms, qcs8300-ride-sx 1.1 ms,
iq-8275-evk 4.2 ms, iq-9075-evk 6.6 ms, qcs9100-ride-sx 7.9 ms); the medians
were 16 us to 3.8 ms. The values near 4 ms were idle-domain wakeups that the
in-policy poller removes. 20 ms is 2.5 times the worst of them and 20 times
schedutil's default 1 ms rate limit for drivers without a transition
latency, so a stalled request path or a vote applied only on a later wakeup
still fails. Override it with `--ceiling-us` for a slower platform.

## Results

- **PASS**: both directions have measured transitions, every other
  request was LMh throttled or capped as defined above, and the worst
  transition per direction is within `--ceiling-us`.
- **FAIL**:
  - a request rejected (errno shown), or reading the attribute failed
    (`read_err`);
  - `cpuinfo_cur_freq` read above `cpuinfo_max_freq`: the driver's `->get()`
    does not report the frequency the policy runs at (the values read and
    their counts are shown);
  - a source that read above a request still in place while
    `scaling_cur_freq` read the target ("source above request", with the
    driver path); with `scaling_cur_freq` anywhere else the request
    counts as unreached, below;
  - a target never reported within `--timeout-ms` and neither capped nor
    LMh throttled (the last value read, whether the request was still held,
    `scaling_cur_freq`, the limits, the LMh evidence, the caps, and every
    value read during the run with its count, which shows a reported
    frequency that never followed any request);
  - a direction above `--ceiling-us`, or a direction with no measured
    transition and no throttled or capped request to explain it;
  - the runtime budget used up, a policy not restored, or cpufreq kernel
    errors during the run;
  - invalid options, `--policies` naming an absent policy, `--method
    setspeed` without the userspace governor, `--method minmax` without the
    performance governor, not root, or no policy while the devicetree
    declares DVFS.
- **SKIP**: no policy and no devicetree DVFS; a policy with a single
  frequency within its limits, without an online CPU, or with neither the
  userspace nor the performance governor; `minmax` while a `cpufreq-cpuN`
  cooling device of the policy is active (named); limits changed by another
  writer during a `minmax` run; a direction where every request was LMh
  throttled or capped; or python3 or basic utilities missing.

A PASS with some policies skipped names them in the final result line, and
the log lists the result of every policy.

The governor and any userspace request are restored after each policy and
on signals. Only `minmax` writes the limits, and its restore follows these
rules. `scaling_max_freq` reads `policy->max`, which includes every freq QoS
cap, so the value restored is the snapshot taken before the run, and
`minmax` is not run while a cpufreq cooling device of the policy is active:
the snapshot would then be the cooling cap, and writing it back would keep
it as the user limit. A limit is written back only while it reads a value
the run left there, the cap of an active cooling device over a higher one,
or, with `scmi-cpufreq`, a value below a target the run left there:
`scmi-cpufreq` applies firmware performance limits as a freq QoS cap that
sysfs does not show, and leaving the run's request under it would keep the
policy pinned at the target once the cap lifts. A value set by another
writer is left in place and the policy is a SKIP. The write is read back for
up to 1 s, as `policy->max` follows it in a queued policy update. A restored
value held at the cap of a cooling device that became active during the run
is reported with the device, not as a failure; one that reads lower for any
other reason is a FAIL with the caps and the driver. A restore that fails
because the policy has no online CPU is retried at the end of the run.
Evidence: `results/CPUFreq_Transition_Latency_KPI/run-*/` under the
invocation directory (client log, `samples.tsv`, the classified unreached
requests, KPI table).

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
