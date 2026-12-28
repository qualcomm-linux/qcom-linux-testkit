# CPUFreq_Stats_Accounting

Functional suite for the CPU frequency driver's statistics
(`CONFIG_CPU_FREQ_STAT`). For every CPUFreq policy it makes a known set of
frequency transitions, on a request path where nothing else moves the
frequency, and checks that `stats/total_trans`, every `stats/trans_table`
cell and `stats/time_in_state` account for exactly those transitions and the
elapsed time. No extra transition is tolerated.

```sh
cd Runner/suites/Kernel/Baseport/CPUFreq_Stats_Accounting
./run.sh [--policies "policy0 policy4"] [--iterations N] [--method auto|setspeed|minmax]
         [--timeout-ms N] [--dwell-ms N] [--max-runtime S]
cat CPUFreq_Stats_Accounting.res
```

## Sequence

1. Probe `stats/`: no directory means cpufreq_stats is not built (SKIP),
   an unreadable `total_trans` is a FAIL.
2. Select the request path (`--method`):
   - `setspeed`: the `userspace` governor, and `scaling_setspeed` writes.
     The store calls `__cpufreq_driver_target()` synchronously, and the
     governor makes no request of its own.
   - `minmax`: the `performance` governor, and `scaling_min_freq` and
     `scaling_max_freq` pinned to the target, the larger first when raising.
     The governor always selects `policy->max`, so of the two limit updates
     only the one that moves `policy->max` changes the frequency: one
     transition per request.
   - `auto` (default): `setspeed` when the userspace governor is
     available, else `minmax` when the performance governor is. A policy
     with neither is SKIP, since every other governor moves the frequency on
     its own.
3. Switch the governor and request the lowest table frequency, confirmed
   on `scaling_cur_freq`. The run then starts from a known table frequency:
   a start outside the requested table (a boost frequency, or an unknown
   one) would make the first move a counted transition that no request
   explains.
4. Wait 1 s for the switch, the start request and any queued policy update
   to finish, then take the baseline snapshot right before the requests.
5. Request every ordered pair of table frequencies within the scaling
   limits (`--iterations` passes), through
   `Runner/utils/cpufreq_kpi_client.py`, which confirms each target on
   `scaling_cur_freq` before the next request and records
   `scaling_min_freq` and `scaling_max_freq` after it. Nothing reads
   `cpuinfo_cur_freq` between the snapshots: a read that differs from
   `policy->cur` makes the core resynchronize (`cpufreq_out_of_sync()`), which
   is itself a counted transition.
6. Take the second snapshot, then restore the governor, any userspace
   request and, for `minmax`, the limits. `scaling_max_freq` reads
   `policy->max`, which includes every freq QoS cap, so `minmax` is not run
   while a `cpufreq-cpuN` cooling device of the policy is active (SKIP,
   naming it): the policy snapshot would then hold the cooling cap, and
   writing it back would keep the cap as the user limit. A limit is written
   back only while it reads a value the run left there, the cap of an
   active cooling device over a higher one, or, with `scmi-cpufreq`, whose
   firmware performance limits are a freq QoS cap that sysfs does not show,
   a value below a target the run left there, so an interrupted run does
   not leave the policy pinned at the target once the cap lifts. One set by
   another writer is left in place and the policy is a SKIP. The write is
   read back for up to 1 s. A restored value held at the cap of a cooling
   device that became active is reported with the device, not as a failure;
   one that reads lower for any other reason is a FAIL with the caps and
   the driver. A restore that fails because the policy has no online CPU is
   retried at the end of the run.
7. If the limits moved during the run (for `setspeed`, away from the
   baseline limits; for `minmax`, away from the target just pinned), for
   example through a cooling device or a firmware limit notification, the
   frequency may have moved without a request. The policy is repeated once,
   with the frequencies the limits allow then, and is a SKIP if the limits
   move again. A rejected request, a failed read or an unreadable limit is
   a FAIL first, never taken for moved limits.

## Checks

`cpufreq_stats_record_transition()` counts a move between two different
valid table indexes, so the expected transitions are the applied requests
that changed the frequency between two table frequencies.

- `total_trans` grew by exactly the number of expected transitions and did
  not fall (a reset).
- Every `trans_table` cell grew by exactly the number of times that
  transition was made: requested cells by their count, every other cell by
  zero. The cells add up to the `total_trans` growth. When `trans_table` is
  unreadable (it fails with `EFBIG` once it exceeds a page), only the total
  is checked and the log says so.
- `time_in_state` (1/100 s): no frequency outside the transitions gained
  time, no counter fell, and the time gained over all frequencies matches
  the elapsed `/proc/uptime` time, within one unit per frequency (each is
  rounded down on its own) plus 2% and 3 units for the snapshot reads.

## Defaults

| Option | YAML | Default | Notes |
| --- | --- | --- | --- |
| `--policies` | `CPUFREQ_POLICIES` | every policy | must exist when given |
| `--iterations` | `STATS_ITERATIONS` | 2 | 1 to 10 passes over every pair |
| `--method` | `STATS_METHOD` | auto | see the sequence |
| `--timeout-ms` | `STATS_TIMEOUT_MS` | 500 | per request, including the start request |
| `--dwell-ms` | `STATS_DWELL_MS` | 10 | time held at each target |
| `--max-runtime` | `STATS_MAX_RUNTIME_S` | 300 | whole run |

A table of n frequencies gives about n * n requests per pass. That is 400
for 20 frequencies, a few seconds per pass at the default dwell.

## Results

- **PASS**: all three counters match the transitions exactly.
- **FAIL**:
  - any counter mismatch (the first one and the counter summary are shown,
    with the caps before and after when a thermal limit changed during the
    run);
  - a request rejected, unreadable, or not reported on `scaling_cur_freq`
    within `--timeout-ms` without moved limits to explain it, including the
    start request, or a limit that could not be read after a request, since
    the transitions to count are then unknown;
  - unreadable stats, the runtime budget used up, a policy not restored, or
    cpufreq kernel errors during the run;
  - invalid options, `--policies` naming an absent policy, `--method`
    naming a request path whose governor is missing, not root, or no policy
    while the devicetree declares DVFS.
- **SKIP**: limits that moved during the run and again on the repeat,
  limits changed by another writer during a `minmax` run, `minmax` while a
  cpufreq cooling device of the policy is active, no stats directory, a
  policy with a single frequency within its limits, without an online CPU,
  or with neither the userspace nor the performance governor, python3 or
  basic utilities missing, or no policy and no devicetree DVFS. A PASS with
  some policies skipped names them in the final result line, and the log
  lists the result of every policy.

Another process reading `cpuinfo_cur_freq` during the run makes the counts
differ, since each read that differs from `policy->cur` is a counted
resynchronization. The mismatch FAIL names that cause and shows the caps
before and after when they changed, so it can be told apart from a stats
defect.
Evidence: `results/CPUFreq_Stats_Accounting/run-*/` under the invocation
directory, one `attemptN/` per attempt (start request and client logs,
`samples.tsv`, both snapshots, the expected transitions and the check
output).

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
