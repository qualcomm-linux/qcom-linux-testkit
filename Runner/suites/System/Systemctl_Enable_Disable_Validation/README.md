# Systemctl_Enable_Disable_Validation

## Purpose

Persistent enablement on `/etc/systemd/system`: `enable` gives `enabled` and a `multi-user.target.wants/<unit>` link that resolves to the unit file; `disable` removes it; `enable --now` leaves the unit `active/running`; `disable` without `--now` keeps it running; `disable --now` gives `disabled` and `inactive/dead`.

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
- `/etc/systemd/system` is read-only (persistent steps SKIP with that reason; use `Systemctl_Enable_Runtime_Validation` for the runtime scope).

## Standalone usage

Copy the repository (or at least `Runner/`) to the target and run as root from
the suite directory, no LAVA, controller or network is needed:

```sh
cd Runner/suites/System/Systemctl_Enable_Disable_Validation
./run.sh            # defaults, same as the LAVA job
./run.sh --help
cat Systemctl_Enable_Disable_Validation.res      # PASS, FAIL or SKIP
```

The kernel log is not involved; the evidence of every systemctl call is also
kept under `results/Systemctl_Enable_Disable_Validation/systemctl_calls.log`. A bad option publishes
`Systemctl_Enable_Disable_Validation.res` with FAIL.
