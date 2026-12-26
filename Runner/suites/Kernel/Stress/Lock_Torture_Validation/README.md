# Lock_Torture_Validation

Loads `locktorture` once per lock type with `nwriters_stress` = 2 x online CPUs
(`--writers auto`), runs `--duration` seconds (default 60) with
`stat_interval=15`, unloads it and parses the kernel log window of that run.

Per type PASS requires: module still loaded for the whole run, `rmmod` success,
`End of test: SUCCESS`, `Writes: Total` greater than 0 with `Fail: 0`, the
expected number of periodic statistic lines, and no BUG/WARNING/lockdep block
or stall line attributed to locktorture symbols. `rw_lock` also needs nonzero
reader statistics. A `FAILURE` verdict, a rejected type or a missing verdict
line is FAIL. Faults of unrelated drivers in the window are not attributed.

SKIP: CONFIG_LOCK_TORTURE_TEST absent or built in, module already held by
another owner, not root, no modprobe, kernel log unreadable.
Build: default image (needs CONFIG_LOCK_TORTURE_TEST=m).

## Parameters

| Option | YAML param | Default |
|---|---|---|
| `--duration` | `DURATION` | `60` |
| `--stat-interval` | `STAT_INTERVAL` | `15` |
| `--types` | `TYPES` | `spin_lock spin_lock_irq rw_lock mutex_lock` |
| `--writers` | `WRITERS` | `auto` |

## Standalone usage

Copy the repository to the target and run as root:
`cd Runner/suites/Kernel/Stress/Lock_Torture_Validation && ./run.sh [options]`. No LAVA, network or
controller is needed; the verdict is written to `Lock_Torture_Validation.res` and the same lines
are printed to stdout. The options map one to one to the YAML params above.
Evidence is under `results/Lock_Torture_Validation/run-*/`.
