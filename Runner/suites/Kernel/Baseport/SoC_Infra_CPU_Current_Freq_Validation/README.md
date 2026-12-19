Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# SoC_Infra_CPU_Current_Freq_Validation

Readability smoke test for the current frequency that each online CPU reports
through cpufreq. For every online CPU, it checks that
`/sys/devices/system/cpu/cpu<N>/cpufreq/scaling_cur_freq` can be read and holds
one positive integer (kHz) within the policy's `cpuinfo_min_freq`..`cpuinfo_max_freq`.
The reader is the shared helper `cpufreq_read_current_freq` in
`Runner/utils/lib_performance.sh`. The suite keeps CPU enumeration, reporting and
the verdict.

## Coverage

This is readability and format smoke coverage. It catches:

- a `cpufreq` directory with no `scaling_cur_freq` file, because that file belongs
  to the core cpufreq attributes and its absence means a broken policy;
- a `scaling_cur_freq` file that cannot be read;
- a value that is not a single positive integer;
- `cpuinfo_min_freq` or `cpuinfo_max_freq` that is missing, unreadable, not a
  positive integer, or has a minimum above the maximum. Both are core cpufreq
  attributes, so the range check is never skipped;
- a value outside the hardware limits of the policy;
- an online CPU that has no `cpufreq` directory although the device tree declares a
  frequency domain for it (see Applicability).

It takes one snapshot per CPU. The `cpufreq` directory of a CPU is a link to its
policy, so CPUs of the same policy read the same policy value, and the values can
differ slightly when the frequency changes between two reads. No particular value
is expected and equality within a policy is not checked. The value is not required
to match an entry of `scaling_available_frequencies`, because a driver can report
a rounded or measured frequency that is not in the table. The test does not verify
that the frequency is correct, that it follows the load or the governor, or that a
transition succeeds. Use `CPUFreq_Validation` for policy control and frequency
transitions.

## Prerequisites

- A cpufreq driver bound to the CPUs of a platform that uses cpufreq. A platform
  whose device tree declares no frequency domain for its CPUs skips the test.
- No root access is needed to run the checks. The test only reads sysfs and the
  device tree and writes nothing outside its report files.
- Base utilities: `cat`, `tr`, `grep`, `readlink`, `sed`, `awk`. `get_online_cpus`
  and the device-tree helpers use `sed` and `awk`, so a missing one must not look
  like missing cpufreq support. They are checked through the shared dependency
  helper, which may install a missing package where the image allows it, and which
  `TESTKIT_IMAGE_ONLY=1` turns off. The test skips when a utility is still
  missing.

The test changes no module, service, mount or setting, so there is nothing to
clean up on the device.

## Applicability

Only online CPUs are checked, as listed in `/sys/devices/system/cpu/online`. An
offline CPU is ignored. This also keeps the test away from a policy whose CPUs are
all offline: such a policy can stay in sysfs, but every attribute of it then fails
to read. The cpufreq link of an online CPU always leads to an active policy.

An online CPU that has no `cpufreq` directory is judged by the device tree, not by
the missing directory alone. The test reads the CPU's own node (the
`/sys/devices/system/cpu/cpu<N>/of_node` link) and treats the CPU as declared when
the node has a `performance-domains`, `qcom,freq-domain` or `operating-points-v2`
property, or a `perf` entry in `power-domain-names` (an SCMI performance domain).
Only properties are used, so no board or SoC name is involved and every cpufreq
provider that follows these bindings is covered.

- **Declared:** the platform expects a policy for this CPU, so the missing policy
  fails the test. It cannot turn into a SKIP, and a valid result from another CPU
  cannot hide it. The log then lists the cpufreq provider nodes of the device tree
  with their platform device and bound driver, and the cpufreq related kernel log
  errors, as evidence for the cause.
- **Not declared, or no device-tree node for the CPU:** the CPU is logged and not
  checked, because the platform gives no sign that it expects cpufreq there.

A CPU that goes offline while the test runs can still make its read fail, so do
not run the test together with CPU hotplug tests.

## Usage

The suite has no command-line options and no environment overrides.

```sh
cd Runner
./run-test.sh SoC_Infra_CPU_Current_Freq_Validation
```

It can also be run directly:

```sh
cd Runner/suites/Kernel/Baseport/SoC_Infra_CPU_Current_Freq_Validation
./run.sh
```

## Results and logs

All files are written to the directory the test is started from. That is the suite
directory when the test runs through `run-test.sh`, the LAVA definition, or
`./run.sh` inside the suite directory:

| File | Content |
|---|---|
| `SoC_Infra_CPU_Current_Freq_Validation.res` | Final verdict: `PASS`, `FAIL` or `SKIP` |
| `cpu_current_freqs.log` | One `cpu<N> <policy> <freq>` line per checked CPU, with the frequency in kHz; a bad CPU shows as `MISSING_ATTRIBUTE`, `READ_ERROR`, `INVALID_VALUE(<value>)`, `INVALID_LIMITS(min=<value> max=<value>)` or `OUT_OF_RANGE(<value> not in <min>..<max>)` in place of the frequency; a CPU the device tree expects a policy for shows as `cpu<N> NO_CPUFREQ_POLICY(...)`; a SKIP records its reason as the only line |
| `cpu_current_freq_diag/` | Kernel-log snapshot and filtered cpufreq errors; written only when a policy the device tree expects is missing |
| `SoC_Infra_CPU_Current_Freq_Validation_stdout_<time>.log` | Captured console output of the run |

The report file is emptied at the start of every run, before any check that can end
the run early, so it never keeps the lines of an earlier run beside the current
result. The lines of `cpu_current_freqs.log` are also replayed in the console
output with the `[CPU-CURRENT-FREQ-KHZ]` label, so a LAVA job log shows every CPU,
its policy and its current frequency in kHz, or the reason for a SKIP, and always
matches the retained file.

These files are runtime output and must not be committed.

## PASS, FAIL and SKIP

| Verdict | Condition |
|---|---|
| PASS | At least one online CPU has a cpufreq directory, every online CPU that has one reports one positive integer in `scaling_cur_freq` within its `cpuinfo_min_freq`..`cpuinfo_max_freq`, and no online CPU is missing a policy the device tree declares. |
| FAIL | An online CPU has a cpufreq directory but no `scaling_cur_freq` file. |
| FAIL | An online CPU's `scaling_cur_freq` cannot be read, is not a single positive integer, or is outside the policy's hardware limits. |
| FAIL | An online CPU's `cpuinfo_min_freq` or `cpuinfo_max_freq` is missing, unreadable, not a positive integer, or the minimum is above the maximum. |
| FAIL | An online CPU has no cpufreq directory and its device-tree node declares a frequency domain. This applies even when other CPUs are valid. |
| FAIL | The report file cannot be created in the current directory. |
| SKIP | No online CPU has a cpufreq directory, and none of them has a frequency domain declared in the device tree (or has no device-tree node at all). |
| SKIP | A required base utility is missing. |

The value is validated with `is_unsigned_number` exactly as read. Only the trailing
newline is dropped, so embedded or surrounding whitespace makes the value invalid.
The same rule applies to both hardware limits, and the range check always runs.

## LAVA publication

The LAVA definition publishes the result with
`send-to-lava.sh SoC_Infra_CPU_Current_Freq_Validation.res --strict --expected-testcase-id SoC_Infra_CPU_Current_Freq_Validation`.
If `run.sh` exits early and leaves no valid result, the publish step fails instead
of reporting nothing. The step is the last one in the definition, so its failure
status is kept.
