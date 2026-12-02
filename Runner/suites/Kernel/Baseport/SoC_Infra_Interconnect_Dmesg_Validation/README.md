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
   `invalid resource`, `failed freq`, `update failed` or `failed to update`.
3. It drops the known harmless messages listed in `IGNORE_PATTERNS` in `run.sh`. The
   first entry is `CPU features: detected: WFx with timeout`.

Any line that remains is a failure and is printed.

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
- Base utility: `grep`. The test never installs packages. It skips when it is
  missing.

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
| `dmesg_snapshot.log` | The captured kernel log |
| `dmesg_access.log` | Diagnostics of the capture (errors printed by `dmesg`) |
| `interconnect_lines.log` | The interconnect-related lines |
| `interconnect_key_lines.log` | The interconnect-related lines that mention an interconnect-specific word, without the bare `cpu` |
| `interconnect_candidates.log` | The lines that contain a critical word |
| `interconnect_ignored.log` | The candidates dropped by `IGNORE_PATTERNS` |
| `interconnect_errors.log` | The lines that cause a failure |
| `SoC_Infra_Interconnect_Dmesg_Validation_stdout_<time>.log` | Captured console output of the run |

The first 50 lines of `interconnect_key_lines.log` are replayed in the console output
with the `[INTERCONNECT-DMESG]` label, and every failing line is printed with its
text, so a LAVA job log shows the evidence. The replay leaves out the bare word
`cpu`, which matches many unrelated lines such as the CPU feature list, and the
module-list dumps printed with a kernel warning (`Modules linked in`) and other
continuation lines. These still count for detection. The other files are kept as
artifacts.

The suite does not report kernel warnings or oopses as such, because they contain none
of the critical words. Use a separate kernel-log check for those.

These files are runtime output and must not be committed.

## PASS, FAIL and SKIP

| Verdict | Condition |
|---|---|
| PASS | The kernel log is readable, it holds at least one interconnect-related line, and no line has a critical word after the ignore list. |
| FAIL | At least one interconnect-related line has a critical word and is not in the ignore list. |
| FAIL | The log files cannot be created in the current directory. |
| SKIP | The kernel log is not accessible or is empty. |
| SKIP | No interconnect-related line is left in the kernel log. |
| SKIP | A required base utility is missing. |

## LAVA publication

The LAVA definition publishes the result with
`send-to-lava.sh SoC_Infra_Interconnect_Dmesg_Validation.res --strict --expected-testcase-id SoC_Infra_Interconnect_Dmesg_Validation`.
If `run.sh` exits early and leaves no valid result, the publish step fails instead
of reporting nothing. The step is the last one in the definition, so its failure
status is kept.
