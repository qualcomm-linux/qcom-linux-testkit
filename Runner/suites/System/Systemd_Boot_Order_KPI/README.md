# Systemd_Boot_Order_KPI

## Purpose

Measure boot milestones since userspace start (sysinit, basic, multi-user, default target), the tightest After= slack and median/min/max latency of systemd-analyze time, blame and critical-chain; goals are optional. Query latency is read from the monotonic clock (/proc/uptime, 10 ms resolution), so a clock step at NTP sync does not distort it; each sample repeats the query back to back until a 200 ms window (at most 100 runs) and reports the mean per run, with the resolution printed. Base build, systemd image, root.

The suite only reads PID 1 state and changes nothing on the target.

## Requirements

- root, `systemctl` and `systemd-analyze` (packagegroup-qcom-utilities on systemd images)
- a finished boot: the suite waits up to `BOOT_TO` seconds for
  `is-system-running` to report `running` or `degraded`

## Standalone usage

```sh
cd Runner/suites/System/Systemd_Boot_Order_KPI
./run.sh --boot-timeout 180 --samples 7 --warmup 1 --goal-target-ms 0 --goal-query-ms 0
cat Systemd_Boot_Order_KPI.res
```

Parameters (YAML param = environment variable = option):

- `BOOT_TO` / `--boot-timeout`: bounded wait for the end of boot, seconds (default 180)
- `SAMPLES` / `--samples`: Latency samples per query (default 7)
- `WARMUP` / `--warmup`: Discarded warm-up runs per query (default 1)
- `GOAL_TARGET_MS` / `--goal-target-ms`: Optional goal for the default target time in ms, 0 = none (default 0)
- `GOAL_QUERY_MS` / `--goal-query-ms`: Optional goal for the median query latency in ms, 0 = none (default 0)

Evidence is written under `results/Systemd_Boot_Order_KPI/` and the key lines are printed to the console.

## Verdicts

- PASS: every check passed.
- FAIL: a tool exits non-zero, an ordering violation is found (both unit
  timestamps are printed), a bad option is given, or the boot did not finish in `BOOT_TO`
  (still starting, or the manager is in `maintenance`, `stopping` or `offline`;
  the failed units are printed).
- SKIP: PID 1 is not systemd, not root, or `systemctl` or `systemd-analyze`
  is absent. Standard systemd images run it as root, so SKIP is the exception.

## Ordering rule

A unit U is checked against each After= unit D that also ran. When D began
activating no later than U, D must have finished (ActiveEnterTimestampMonotonic,
or for a oneshot without RemainAfterExit, which never becomes active, its
InactiveEnterTimestampMonotonic) no later than U's InactiveExitTimestampMonotonic. The manager guarantees this for jobs of one
transaction. A D that began after U was never queued with it and is listed as
"late", not as a violation. A service D that was restarted (NRestarts > 0) had its
first start fail, which releases the units ordered after it; such an edge is listed as
"restarted" with the count, not as a violation. Units with zero timestamps are listed as not run and ignored.
