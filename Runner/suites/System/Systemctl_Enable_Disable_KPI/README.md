# Systemctl_Enable_Disable_KPI

## Purpose

Measures how long PID 1 takes to answer `systemctl enable`, `disable`, `enable --now`, `disable --now` and `daemon-reload` for one test unit (workload: `Type=simple` sleep unit, base image). Each round is checked (is-enabled, ActiveState/SubState) so a fast failure is not reported as a fast result. The table with samples, min, median and max in milliseconds goes to the console and `results/Systemctl_Enable_Disable_KPI/kpi_table.txt`. The duration includes the bounded-call helper, which polls every 10 ms when `sleep` supports fractions (otherwise once per second, and the console says so). PASS when all samples were collected with verified state; FAIL when a goal given with `--max-median-ms` is missed or samples are missing.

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
| `--warmup` | `WARMUP` | 2 | rounds that are run but not recorded |
| `--samples` | `SAMPLES` | 10 | recorded rounds (3-1000) |
| `--max-median-ms` | `MAX_MEDIAN_MS` | 0 | optional goal for every median in ms, 0 = report only |

## SKIP conditions

- PID 1 is not systemd, or `systemctl` is absent.
- Not run as root.
- `/run/systemd/system` is not writable.

With a read-only `/etc/systemd/system` the suite still runs: the unit is placed in `/run/systemd/system` and every enable/disable uses `--runtime` (expected state `enabled-runtime`, links under `/run`).

## Standalone usage

Copy the repository (or at least `Runner/`) to the target and run as root from
the suite directory, no LAVA, controller or network is needed:

```sh
cd Runner/suites/System/Systemctl_Enable_Disable_KPI
./run.sh            # defaults, same as the LAVA job
./run.sh --help
cat Systemctl_Enable_Disable_KPI.res      # PASS, FAIL or SKIP
```

The kernel log is not involved; the evidence of every systemctl call is also
kept under `results/Systemctl_Enable_Disable_KPI/systemctl_calls.log`. A bad option publishes
`Systemctl_Enable_Disable_KPI.res` with FAIL.
