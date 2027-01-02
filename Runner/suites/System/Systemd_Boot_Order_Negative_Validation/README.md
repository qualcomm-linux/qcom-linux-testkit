# Systemd_Boot_Order_Negative_Validation

## Purpose

Check the ordering checker against planted violations, and that systemd-analyze rejects an unknown verb and option, reports an After= cycle in verify and fails on a missing unit file. Base build, systemd image, root.

The suite only reads PID 1 state and changes nothing on the target.

## Requirements

- root, `systemctl` and `systemd-analyze` (packagegroup-qcom-utilities on systemd images)
- a finished boot: the suite waits up to `BOOT_TO` seconds for
  `is-system-running` to report `running` or `degraded`

## Standalone usage

```sh
cd Runner/suites/System/Systemd_Boot_Order_Negative_Validation
./run.sh --boot-timeout 180
cat Systemd_Boot_Order_Negative_Validation.res
```

Parameters (YAML param = environment variable = option):

- `BOOT_TO` / `--boot-timeout`: bounded wait for the end of boot, seconds (default 180)

Evidence is written under `results/Systemd_Boot_Order_Negative_Validation/` and the key lines are printed to the console.

## Verdicts

- PASS: every check passed.
- FAIL: a tool exits non-zero, an ordering violation is found (both unit
  timestamps are printed), a bad option is given, or the boot did not finish in `BOOT_TO`
  (still starting, or the manager is in `maintenance`, `stopping` or `offline`;
  the failed units are printed).
- SKIP: PID 1 is not systemd, not root, or `systemctl` or `systemd-analyze`
  is absent, or `systemd-analyze` has no `verify` verb (the verify checks did
  not run, so the earlier PASS results do not make the test PASS; a FAIL
  recorded before still FAILs). Standard systemd images run it as root, so SKIP is the exception.

## Ordering rule

A unit U is checked against each After= unit D that also ran. When D began
activating no later than U, D must have finished (ActiveEnterTimestampMonotonic,
or for a oneshot without RemainAfterExit, which never becomes active, its
InactiveEnterTimestampMonotonic) no later than U's InactiveExitTimestampMonotonic. The manager guarantees this for jobs of one
transaction. A D that began after U was never queued with it and is listed as
"late", not as a violation. A service D that was restarted (NRestarts > 0) had its
first start fail, which releases the units ordered after it; such an edge is listed as
"restarted" with the count, not as a violation. Units with zero timestamps are listed as not run and ignored.
