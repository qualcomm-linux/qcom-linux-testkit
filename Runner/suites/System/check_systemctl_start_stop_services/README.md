# adsprpcd_service

Validates stop/start behavior for `adsprpcd.service` on the DUT. It runs
locally on a systemd-based Linux device and does not use `adb`.

## What it checks

The test first checks runtime device-tree applicability. It runs the
stop/start assertions only when a complete, readable runtime DT contains an
enabled FastRPC channel labelled `adsp`. The domain label is read from the
channel node, which may be the parent of a `compute-cb` node. It correlates
each discovered domain with its `/dev/fastrpc-*` endpoints and the unit's
systemd conditions. It waits up to 30 seconds for an ADSP endpoint and
`adsprpcd.service` to become ready, then stops the service and checks for
`inactive/dead`, starts it, and checks that it returns to `active/running`.
When readable DT confirms ADSP is not enabled, the optional ADSP test reports
`SKIP`; missing or unreadable DT evidence reports `FAIL` because applicability
is unresolved. Unit property queries have a 5-second timeout, command
submission has a 10-second timeout, and transaction polling has a 30-second
timeout. If a check fails or the runner receives a signal,
shared result cleanup cancels any owned command, restores the service when
needed, and verifies that it is active/running before cleanup completes.

## Requirements

- The DUT must use systemd and provide `systemctl`, a readable runtime device
  tree, and the ADSP FastRPC endpoint when an enabled ADSP channel is present.
- Run on a dedicated test device. Stopping this service can affect
  DSP-related functionality during the test.
- Keep `Runner/init_env` and `Runner/utils` with the suite in a testkit
  checkout.
- The suite directory must be writable for result and diagnostic files.

## Run

From the repository root:

```sh
cd Runner/suites/System/check_systemctl_start_stop_services
./run.sh
```

The LAVA definition is
`check_systemctl_start_stop_services.yaml` in this directory. The script
accepts no command-line options.

## Results, logs, and cleanup

- **PASS** means the service was active before the test, stopped successfully,
  and returned to active/running after restart.
- **FAIL** means applicability evidence is incomplete, an enabled ADSP channel
  is missing its runtime endpoint/service readiness, or a required state
  transition or command failed.
- **SKIP** means complete runtime DT confirms that no enabled ADSP FastRPC
  channel applies to the DUT.

The result file is `adsprpcd_service.res`. Command output is retained in
`adsprpcd_service.state.command.log`; the shared test library also captures console
output in a timestamped `*_stdout_*.log` file in the suite directory by
default. On detected failures or interruption after the initial state check,
cleanup verifies or restores the service and records cleanup failure if it
cannot confirm the service is active/running.
