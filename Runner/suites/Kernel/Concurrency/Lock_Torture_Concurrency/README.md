# Lock_Torture_Concurrency

Per lock type starts `--hogs` CPU busy loops (default online CPUs, max 16), a
fork/exec client and a procfs/sysfs reader client, together, then loads
locktorture for `--duration` seconds. The background clients are stopped through a
stop file, waited with a bounded wait, and each must report a nonzero iteration
count (a missing report means it died or hung). Torture checks are those of
Lock_Torture_Validation.

SKIP: as Lock_Torture_Validation. Build: default image.

## Parameters

| Option | YAML param | Default |
|---|---|---|
| `--duration` | `DURATION` | `30` |
| `--stat-interval` | `STAT_INTERVAL` | `10` |
| `--types` | `TYPES` | `spin_lock rw_lock mutex_lock` |
| `--writers` | `WRITERS` | `auto` |
| `--hogs` | `HOGS` | `auto` |

## Standalone usage

Copy the repository to the target and run as root:
`cd Runner/suites/Kernel/Concurrency/Lock_Torture_Concurrency && ./run.sh [options]`. No LAVA, network or
controller is needed; the verdict is written to `Lock_Torture_Concurrency.res` and the same lines
are printed to stdout. The options map one to one to the YAML params above.
Evidence is under `results/Lock_Torture_Concurrency/run-*/`.
