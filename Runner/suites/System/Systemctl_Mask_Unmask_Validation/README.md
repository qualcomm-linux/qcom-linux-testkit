# Systemctl_Mask_Unmask_Validation

## Purpose

Masking: `mask` gives `is-enabled=masked`, `LoadState=masked` and a `/dev/null` symlink in `/etc/systemd/system`; `start` and `enable` are refused; `unmask` gives `disabled`/`loaded` and the unit starts again; `mask --now` stops a running unit. The unit file lives in `/run/systemd/system` because `systemctl mask` refuses to replace a regular unit file in `/etc` of the same name.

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
- `/etc/systemd/system` is read-only (persistent mask symlinks cannot be created).

## Standalone usage

Copy the repository (or at least `Runner/`) to the target and run as root from
the suite directory, no LAVA, controller or network is needed:

```sh
cd Runner/suites/System/Systemctl_Mask_Unmask_Validation
./run.sh            # defaults, same as the LAVA job
./run.sh --help
cat Systemctl_Mask_Unmask_Validation.res      # PASS, FAIL or SKIP
```

The kernel log is not involved; the evidence of every systemctl call is also
kept under `results/Systemctl_Mask_Unmask_Validation/systemctl_calls.log`. A bad option publishes
`Systemctl_Mask_Unmask_Validation.res` with FAIL.
