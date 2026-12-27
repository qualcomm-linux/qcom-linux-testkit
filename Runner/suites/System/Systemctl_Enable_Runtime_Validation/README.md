# Systemctl_Enable_Runtime_Validation

## Purpose

Runtime scope of enablement: `enable --runtime` gives `enabled-runtime` with the link below `/run/systemd/system` and no link below `/etc/systemd/system`; `disable --runtime` removes it; `--now` variants start and stop the unit. Runs on a read-only `/etc` too (the unit is then placed in `/run`).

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

## SKIP conditions

- PID 1 is not systemd, or `systemctl` is absent.
- Not run as root.
- `/run/systemd/system` is not writable.

## Standalone usage

Copy the repository (or at least `Runner/`) to the target and run as root from
the suite directory, no LAVA, controller or network is needed:

```sh
cd Runner/suites/System/Systemctl_Enable_Runtime_Validation
./run.sh            # defaults, same as the LAVA job
./run.sh --help
cat Systemctl_Enable_Runtime_Validation.res      # PASS, FAIL or SKIP
```

The kernel log is not involved; the evidence of every systemctl call is also
kept under `results/Systemctl_Enable_Runtime_Validation/systemctl_calls.log`. A bad option publishes
`Systemctl_Enable_Runtime_Validation.res` with FAIL.
