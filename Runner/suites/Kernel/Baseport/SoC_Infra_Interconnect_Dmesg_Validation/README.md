Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# SoC_Infra_Interconnect_Dmesg_Validation

Checks the kernel log for critical messages from the interconnect (NoC), RPMh,
BCM and CPU frequency drivers.

## Coverage

The test captures the kernel log once and works in three steps:

1. It selects the lines that mention the interconnect-related drivers. The line may
   contain any of `snoc`, `cnoc`, `qnoc`, `icc`, `rpmh`, `bcm`, `core-init`,
   `interconnect`, `cpufreq` or `cpu`, in any case.
2. Among those lines it looks for a critical message: `timed out`, `timeout`,
   `invalid resource`, `failed freq`, `update failed` or `failed to update`, and two
   exact kernel messages that carry none of those words:
   - `Error sending AMC RPMH requests (<errno>)`, and the same with `WAKE` or
     `SLEEP`. The BCM voter (`bcm-voter.c`) prints it when an RPMh vote fails, for
     example with `-110` for a timeout.
   - `CPUFreq HW driver failed to register`, printed by `qcom-cpufreq-hw.c` when the
     driver cannot register with the cpufreq core.
3. It drops the known harmless messages listed in `IGNORE_PATTERNS` in `run.sh`. The
   entries are `CPU features: detected: WFx with timeout`, and a vote error that
   ends in `(-517)`. That value is `EPROBE_DEFER`, a request to retry the probe,
   which is a deferral and not a failed vote.

Any line that remains is a failure and is printed.

The kernel log is captured by the shared `scan_dmesg_errors` helper, with the
`journalctl -k` fallback enabled, and the result is gated on its
`DMESG_ACCESS_STATUS`. A capture whose command failed is discarded even when it
holds some text, so an incomplete log is never classified as a clean one. The
helper is used for the capture only. The verdict comes from the three steps above,
which read the retained snapshot without capturing again.

This is a message-based check on the kernel log:

- It only sees what is still in the kernel ring buffer, so run it early after boot.
  When the log has wrapped and no interconnect-related line is left, the test skips
  instead of passing.
- The word `cpu` is broad, and `timeout` is a generic word, so a message from an
  unrelated driver can be flagged. Add it to `IGNORE_PATTERNS` once it is confirmed
  as harmless.
- It does not check that the interconnect works, only that the log has no critical
  error. The interconnect state is in `/sys/kernel/debug/interconnect`.

## Prerequisites

- Access to the kernel log: `dmesg`, or `journalctl -k`, or `/var/log/kern.log`. On
  images with `kernel.dmesg_restrict` set, root is needed. The test skips when the
  log is not accessible.
- Base utilities: `grep` for the classifier and `awk` for the shared replay helper
  `log_file_with_label_escaped`. They are checked through the shared dependency
  helper, which may install a missing package where the image allows it, and which
  `TESTKIT_IMAGE_ONLY=1` turns off. The test skips when one of them is still missing.

The test only reads the kernel log. It changes no module, service, mount or
setting, so there is nothing to clean up on the device.

## Usage

The suite has no command-line options and no environment overrides.

```sh
cd Runner
./run-test.sh SoC_Infra_Interconnect_Dmesg_Validation
```

It can also be run directly:

```sh
cd Runner/suites/Kernel/Baseport/SoC_Infra_Interconnect_Dmesg_Validation
./run.sh
```

## Results and logs

All files are written to the directory the test is started from. That is the suite
directory when the test runs through `run-test.sh`, the LAVA definition, or
`./run.sh` inside the suite directory:

| File | Content |
|---|---|
| `SoC_Infra_Interconnect_Dmesg_Validation.res` | Final verdict: `PASS`, `FAIL` or `SKIP` |
| `kernel/dmesg_snapshot.log` | The captured kernel log |
| `kernel/dmesg_access.log` | Diagnostics of the capture: the command, its status, `dmesg_restrict` and the capabilities |
| `kernel/journalctl_kernel.log` | The `journalctl -k` capture, written only when the fallback ran |
| `kernel/dmesg_errors*.log` | Written by the shared helper. They stay empty here, because the helper runs with a module name that matches no driver and the suite classifies the snapshot itself |
| `interconnect_lines.log` | The interconnect-related lines |
| `interconnect_key_candidates.log` | The lines with an interconnect-specific word, before the continuation lines are removed |
| `interconnect_key_lines.log` | The interconnect-related lines that mention an interconnect-specific word, without the bare `cpu` |
| `interconnect_candidates.log` | The lines that contain a critical message |
| `interconnect_ignore.patterns` | The patterns of `IGNORE_PATTERNS` that were applied |
| `interconnect_ignored.log` | The candidates dropped by `IGNORE_PATTERNS` |
| `interconnect_errors.log` | The lines that cause a failure |
| `SoC_Infra_Interconnect_Dmesg_Validation_stdout_<time>.log` | Captured console output of the run |

Every artifact is emptied or removed at the start of a run, so no file of an earlier
run stays beside the current result.

The first 50 lines of `interconnect_key_lines.log` are replayed in the console output
with the `[INTERCONNECT-DMESG]` label, and every failing or ignored line is printed
with its text, so a LAVA job log shows the evidence. The replay leaves out the bare
word `cpu`, which matches many unrelated lines such as the CPU feature list, and the
module-list dumps printed with a kernel warning (`Modules linked in`) and other
continuation lines. These still count for detection. The other files are kept as
artifacts.

LAVA reads the console for protocol tokens such as `<LAVA_SIGNAL_TESTCASE ...>`. A
result that an earlier run published through the kernel log (the `KMSG` transport of
`send-to-lava.sh`) returns in `dmesg`, and replaying it unchanged would make LAVA
record another testcase. Every displayed copy of a kernel-log line, that is the
replay, the ignored lines and the failing lines, therefore goes through the shared
`log_file_with_label_escaped` helper, which turns `<LAVA_` into `< LAVA_`. The access
diagnostics are replayed by `scan_dmesg_errors` through the same helper. The artifact
files keep the line as captured.

The suite does not report kernel warnings or oopses as such, because they contain none
of the critical words. Use a separate kernel-log check for those.

These files are runtime output and must not be committed.

## PASS, FAIL and SKIP

| Verdict | Condition |
|---|---|
| PASS | The kernel log was captured completely, it holds at least one interconnect-related line, and no line has a critical message after the ignore list. |
| FAIL | At least one interconnect-related line has a critical message and is not in the ignore list. |
| FAIL | The log files cannot be created in the current directory. |
| FAIL | A classifier step cannot run: `grep` ends with a read, write or usage error (any status except 0 for a match and 1 for no match), or the line counts of the steps do not add up. The output of a step that could not run is never read as "nothing found". |
| SKIP | The kernel log is not accessible or is empty. This includes a `dmesg` that failed after printing part of the log and a failed `journalctl` fallback. |
| SKIP | No interconnect-related line is left in the kernel log. |
| SKIP | A required base utility is missing. |

## Self-test

`fixtures/check_fixtures.sh` runs the real `run.sh` against the sample kernel logs in
`fixtures/`, through a stand-in `dmesg`, `journalctl` and `grep` placed first in
`PATH`. The capture, the access gate and the classifier therefore run as on a
device, but no real kernel log is read and nothing is written outside a temporary
directory. Run it on any Linux host:

```sh
cd Runner/suites/Kernel/Baseport/SoC_Infra_Interconnect_Dmesg_Validation
./fixtures/check_fixtures.sh
```

The samples are synthetic: the kernel messages are quoted from the kernel source and
the other lines are filler. Each starts with a `# EXPECT verdict=... errors=...
ignored=...` line that the stand-in removes before it replays the log.

| Sample | Expected |
|---|---|
| `fail_bcm_amc_vote.log`, `fail_bcm_wake_sleep_vote.log` | FAIL: the BCM vote error with `AMC`, `WAKE` and `SLEEP` |
| `fail_cpufreq_register.log` | FAIL: `CPUFreq HW driver failed to register` |
| `fail_existing_patterns.log` | FAIL: the original critical words still work |
| `fail_lava_signal_in_error_line.log` | FAIL, and the LAVA token is escaped on the console and raw in the artifact |
| `pass_clean.log` | PASS |
| `pass_wfx_timeout_ignored.log`, `pass_deferred_vote_ignored.log` | PASS: the two ignored messages |
| `pass_lava_signal_replayed.log` | PASS, and the replayed LAVA token is escaped on the console and raw in the artifact |
| `skip_no_interconnect_lines.log` | SKIP: no interconnect-related line is left |

The script also checks the access cases (a `dmesg` that fails after partial output,
a denied `dmesg` with and without a `journalctl` fallback) and the failure of single
classifier steps. It prints one line per case and exits with status 1 when any case
differs from its expectation.

## LAVA publication

The LAVA definition publishes the result with
`send-to-lava.sh SoC_Infra_Interconnect_Dmesg_Validation.res --strict --expected-testcase-id SoC_Infra_Interconnect_Dmesg_Validation`.
If `run.sh` exits early and leaves no valid result, the publish step fails instead
of reporting nothing. The step is the last one in the definition, so its failure
status is kept.
