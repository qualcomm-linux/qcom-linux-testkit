# CPUFreq_Governor_Bus_Vote_Latency_KPI

Measures, per CPUFreq policy whose CPU OPP table carries `opp-peak-kBps`, the
milliseconds from a `scaling_setspeed` write (userspace governor, policy
minimum <-> maximum) until `interconnect_summary` shows the OPP peak of the
new frequency (`qcom_cpufreq_hw_target_index()` -> `qcom_cpufreq_set_bw()`).
Base build, debugfs and root required. The clock is /proc/uptime (10 ms
resolution), the poll loop is not rate limited.

`--warmup` transitions are discarded, then `--samples` per direction are
reported as min/median/max in the console table and
`results/<suite>/run-*/kpi.tbl`.

- PASS: every transition showed its vote within `--timeout-ms` (default
  2000); a failing `--goal-ms` (optional, none by default) on the median FAILs.
- FAIL: a vote never appears within the timeout, or the OPP table has no
  `cpu<N>` request.
- SKIP: no policy with an `opp-peak-kBps` table and two distinct peaks. Boards
  whose CPU votes only through qcom-bwmon (traffic driven) have no
  request-to-vote latency and are logged and skipped. The suite therefore ends
  SKIP on bwmon-only boards (for example Eliza) and measures only boards with
  `opp-peak-kBps`. Latency is polled from the shell with `/proc/uptime`
  (10 ms resolution) and includes polling tool cost, so it is an upper bound of
  the driver latency.

Governor, limits and setspeed are restored on exit.

## Standalone usage

```sh
./run.sh [--samples 7] [--warmup 2] [--timeout-ms 2000] [--goal-ms N]
```

LAVA parameters: `SAMPLES`, `WARMUP`, `TIMEOUT_MS`, `GOAL_MS` (empty = none).
