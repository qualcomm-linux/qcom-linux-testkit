# Systemctl_Enable_Disable_Stability

## Purpose

A unit is enabled and disabled many times, as happens across package installs and service reconfiguration. Each iteration runs enable, disable, `enable --now`, `disable --now`, `enable --runtime` and `disable --runtime` and verifies is-enabled, ActiveState/SubState and links after each step. The first failing iteration is reported. The console prints one line per iteration with duration, PID 1 open descriptors and MemAvailable, and the end state must be clean (disabled, inactive, no links, PID 1 still systemd).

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
| `--iterations` | `ITERATIONS` | 20 | cycles to run (1-100000) |
| `--duration` | `DURATION` | 0 | run this many seconds instead of ITERATIONS (0 = off) |
| `--max-fd-growth` | `MAX_FD_GROWTH` | 0 | goal for PID 1 descriptor growth over the run, 0 = report only (no goal is invented from one run) |

## SKIP conditions

- PID 1 is not systemd, or `systemctl` is absent.
- Not run as root.
- `/run/systemd/system` is not writable.
- `/etc/systemd/system` read-only: the unit is placed in `/run/systemd/system` and every enable/disable runs with `--runtime` (expected state `enabled-runtime`, links under `/run`); the console prints the selected scope.

## Standalone usage

Copy the repository (or at least `Runner/`) to the target and run as root from
the suite directory, no LAVA, controller or network is needed:

```sh
cd Runner/suites/System/Systemctl_Enable_Disable_Stability
./run.sh            # defaults, same as the LAVA job
./run.sh --help
cat Systemctl_Enable_Disable_Stability.res      # PASS, FAIL or SKIP
```

The kernel log is not involved; the evidence of every systemctl call is also
kept under `results/Systemctl_Enable_Disable_Stability/systemctl_calls.log`. A bad option publishes
`Systemctl_Enable_Disable_Stability.res` with FAIL.
