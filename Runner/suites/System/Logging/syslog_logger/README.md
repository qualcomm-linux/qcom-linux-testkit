# syslog_logger

Verifies that a message written with `logger` reaches the active syslog sink.
The test runs locally on the DUT and does not use `adb`.

## What this test checks

The test writes a message with a fresh per-run token and checks candidate files
under `/var/log`. It selects a file sink only if that exact token is found. If
no file receives the message, it checks the current boot journal with a bounded
query. The logger tag is:

```text
qcom_syslog_logger
```

The test uses one 15-second monotonic deadline for the complete delivery check.
File and current-boot journal lookups share that budget; journal query timeouts
and retry sleeps are capped by the time remaining. The test therefore does not
restart a full timeout for each retry.

## Requirements

- `logger` and `awk` must be available to the test.
- A readable file sink or accessible current boot journal must receive the
  message.

## Result semantics

- **PASS** when the exact per-run token is found in the selected file or journal sink.
- **FAIL** when the message cannot be written or no readable sink receives it before timeout.

## Output

The test writes `syslog_logger.res` in its invocation directory. Per-run
diagnostics are stored under a unique directory in `results/syslog_logger/`.
