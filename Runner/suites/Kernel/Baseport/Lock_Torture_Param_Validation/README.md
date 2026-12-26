# Lock_Torture_Param_Validation

Functional breadth cases (6 checks): unknown `torture_type` rejected and the
supported-type list names spin_lock, spin_lock_irq, rw_lock, mutex_lock;
module not left loaded after a rejected load; `nwriters_stress=0` rejected with
"must run at least one locking thread"; `nwriters_stress=1 stat_interval=0`
and `stat_interval=1` run `--run-seconds` with `End of test: SUCCESS`; a
normal load afterwards still works.

SKIP: as Lock_Torture_Validation. Build: default image.

## Parameters

| Option | YAML param | Default |
|---|---|---|
| `--run-seconds` | `RUN_SECONDS` | `6` |

## Standalone usage

Copy the repository to the target and run as root:
`cd Runner/suites/Kernel/Baseport/Lock_Torture_Param_Validation && ./run.sh [options]`. No LAVA, network or
controller is needed; the verdict is written to `Lock_Torture_Param_Validation.res` and the same lines
are printed to stdout. The options map one to one to the YAML params above.
Evidence is under `results/Lock_Torture_Param_Validation/run-*/`.
