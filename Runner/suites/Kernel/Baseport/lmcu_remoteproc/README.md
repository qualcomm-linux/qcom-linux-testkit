# lmcu_remoteproc

Validates the LMCU remoteproc, which Linux registers as `lpaicp`. The suite has no
test logic of its own. Its YAML calls the shared DSP runner with
`../cdsp_remoteproc/run.sh --firmware lpaicp --testname lmcu_remoteproc`, so it
uses the same readiness, restart and cleanup logic as the other DSP suites. The
small `run.sh` here only makes the suite reachable from `Runner/run-test.sh`.

## Prerequisites

- A target whose device tree describes an `lpaicp` remoteproc. Other targets skip.
- Image-provided shell, `awk` and sysfs tools. Nothing is installed at run time.
- `root` access to `/sys/class/remoteproc` for the optional restart check.

## Usage

```sh
cd Runner/suites/Kernel/Baseport/lmcu_remoteproc
./run.sh
./run.sh --boot-to 30
./run.sh --ssr --stop-to 10 --start-to 20
```

From the `Runner` directory, `./run-test.sh lmcu_remoteproc` runs the same default
check. `run.sh` passes its arguments to
`../cdsp_remoteproc/run.sh --firmware lpaicp --testname lmcu_remoteproc`, whose
options are documented in `../cdsp_remoteproc/README.md`. Run from this directory
so the diagnostics land here.

## LAVA parameters

| Parameter | Default | Meaning |
|---|---|---|
| `BOOT_TO` | 10 | Passive boot-readiness deadline per instance, in seconds |
| `STOP_TO` | 10 | Stop timeout, used only when `SSR` is 1 |
| `START_TO` | 10 | Start timeout, used only when `SSR` is 1 |
| `POLL_I` | 1 | State poll interval, in seconds |
| `SSR` | 0 | Set to 1 to add a stop/start cycle. Off by default |

The definition removes any previous `lmcu_remoteproc.res` before the run and
publishes with `--strict --expected-testcase-id lmcu_remoteproc`, so a missing or
stale result cannot be reported as a pass.

## Results

`lmcu_remoteproc.res` contains `lmcu_remoteproc PASS`, `FAIL` or `SKIP`.

- PASS: every `lpaicp` instance reaches `running` without crash evidence and, with
  `--ssr`, stops, starts and stays healthy.
- FAIL: an instance does not become ready, a crash is found, a stop or start step
  fails, or an enabled `lpaicp` node has no registered remoteproc.
- SKIP: the target does not describe `lpaicp`, or required tools are missing.

Diagnostics are written to `results/lmcu_remoteproc/run-*/` in this directory.
Do not commit them.

## Cleanup

A passive run writes nothing to the remoteproc. With `--ssr`, only the instance
stopped by the run is started again, and any pending stop or start is cancelled
first if the run is interrupted.

Use `--ssr` only on a validation setup, because restarting the processor can
disturb workloads that depend on it.
