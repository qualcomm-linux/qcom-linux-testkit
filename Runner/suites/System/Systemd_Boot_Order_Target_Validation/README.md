# Systemd_Boot_Order_Target_Validation

## Purpose

Check the default target is active, the standard targets activated in order and are configured After= each other, and that the critical-chain times are parent-ordered and match the unit ActiveEnter timestamps. Base build, systemd image, root.

The suite only reads PID 1 state and changes nothing on the target.

## Requirements

- root, `systemctl` and `systemd-analyze` (packagegroup-qcom-utilities on systemd images)
- a finished boot: the suite waits up to `BOOT_TO` seconds for
  `is-system-running` to report `running` or `degraded`

## Standalone usage

```sh
cd Runner/suites/System/Systemd_Boot_Order_Target_Validation
./run.sh --boot-timeout 180
cat Systemd_Boot_Order_Target_Validation.res
```

Parameters (YAML param = environment variable = option):

- `BOOT_TO` / `--boot-timeout`: bounded wait for the end of boot, seconds (default 180)

Evidence is written under `results/Systemd_Boot_Order_Target_Validation/` and the key lines are printed to the console.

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

In the critical-chain check, an entry printed later than its parent is listed
as "PERPETUAL", not as a violation, when either unit has `Perpetual=yes`
(`-.slice`, `system.slice`, `-.mount`, `init.scope`): PID 1 creates these units
active at startup and no job starts them, so their timestamps carry no job order.
Their chain times are still compared with the unit timestamps.
