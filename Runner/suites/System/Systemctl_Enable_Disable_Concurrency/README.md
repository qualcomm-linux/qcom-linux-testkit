# Systemctl_Enable_Disable_Concurrency

## Purpose

Several clients talk to PID 1 at once, as service managers, package scripts and operators do. N background clients (one test unit each) run `enable --now` together with a client doing three `daemon-reload` calls, then half of them `disable --now`, then opposite operations at once, then the rest. After every phase each PID is waited for and the state of every unit (is-enabled, ActiveState/SubState, wants link) is verified, including that units not touched in a phase keep their state.

The suite creates uniquely named test-owned units
(`qcom-linux-testkit-<tag>-<pid>-<n>.service`, `Type=simple`, `sleep 3600`,
`[Install] WantedBy=multi-user.target`), drives `systemctl` with a bounded
deadline on every call, and prints each command, its exit status and output to
the console. Build requirement: base image (systemd, root, writable
`/run`). All created units, links and masks are removed on exit, failure and
signal, followed by `daemon-reload`.

## Parameters

| Option | YAML param | Default | Meaning |
|---|---|---|---|
| `--ctl-timeout` | `CTL_TIMEOUT` | 20 | deadline of every systemctl call in seconds (1-600) |
| `--workers` | `WORKERS` | 4 | overlapping clients, one unit each (2-32) |

## SKIP conditions

- PID 1 is not systemd, or `systemctl` is absent.
- Not run as root.
- `/run/systemd/system` is not writable.

With a read-only `/etc/systemd/system` the suite still runs: the unit is placed in `/run/systemd/system` and every enable/disable uses `--runtime` (expected state `enabled-runtime`, links under `/run`).

## Standalone usage

Copy the repository (or at least `Runner/`) to the target and run as root from
the suite directory, no LAVA, controller or network is needed:

```sh
cd Runner/suites/System/Systemctl_Enable_Disable_Concurrency
./run.sh            # defaults, same as the LAVA job
./run.sh --help
cat Systemctl_Enable_Disable_Concurrency.res      # PASS, FAIL or SKIP
```

The kernel log is not involved; the evidence of every systemctl call is also
kept under `results/Systemctl_Enable_Disable_Concurrency/systemctl_calls.log`. A bad option publishes
`Systemctl_Enable_Disable_Concurrency.res` with FAIL.
