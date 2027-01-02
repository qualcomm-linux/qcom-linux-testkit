# Systemd_Boot_Order_Stability

## Purpose

Repeat the boot ordering validation (default 10 iterations, optional duration) and check each round, immutability of boot timestamps and that PID 1 keeps its identity and descriptor count. The kernel log of the run is scanned: a fault block (oops, BUG, WARNING, lockup, hung task) raised by a systemd process or attributed to cgroup core code (a `kernel/cgroup/` location or a `cgroup_`/`css_` frame; memcg, `obj_cgroup` and cgroup BPF frames belong to their caller) is a FAIL, other owners' fault blocks are printed and not counted. Base build, systemd image, root.

The suite only reads PID 1 state and changes nothing on the target.

## Requirements

- root, `systemctl` and `systemd-analyze` (packagegroup-qcom-utilities on systemd images)
- a finished boot: the suite waits up to `BOOT_TO` seconds for
  `is-system-running` to report `running` or `degraded`

## Standalone usage

```sh
cd Runner/suites/System/Systemd_Boot_Order_Stability
./run.sh --boot-timeout 180 --iterations 10 --duration 0 --fd-growth-max 10
cat Systemd_Boot_Order_Stability.res
```

Parameters (YAML param = environment variable = option):

- `BOOT_TO` / `--boot-timeout`: bounded wait for the end of boot, seconds (default 180)
- `ITERATIONS` / `--iterations`: Snapshot and check rounds (default 10)
- `DURATION` / `--duration`: Extra seconds to keep iterating, 0 = none (default 0)
- `FD_GROWTH_MAX` / `--fd-growth-max`: Allowed growth of PID 1 open descriptors after warm-up iteration 1 (default 10)

Evidence is written under `results/Systemd_Boot_Order_Stability/` and the key lines are printed to the console.

## Verdicts

- PASS: every check passed.
- FAIL: a tool exits non-zero, an ordering violation is found (both unit
  timestamps are printed), a counted kernel fault is logged during the run, PID 1 descriptors grow by more than `FD_GROWTH_MAX` from the count after iteration 1, `/proc/1/fd` cannot be listed (growth not measured), a bad option is given, or the boot did not finish in `BOOT_TO`
  (still starting, or the manager is in `maintenance`, `stopping` or `offline`;
  the failed units are printed).
- SKIP (kernel scan step only, other results still decide): the kernel log cannot be read; the
  dmesg exit status and error are printed.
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
