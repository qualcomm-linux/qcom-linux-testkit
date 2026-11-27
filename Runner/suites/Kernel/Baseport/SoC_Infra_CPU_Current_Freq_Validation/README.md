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
  frequency domain for it (see Applicability);
- an online CPU list that cannot be read or is empty. One CPU is always online to
  run the test, so this is a fault of the system and not a reason to skip.

By default it takes one snapshot per CPU. `SAMPLES` (see Usage) repeats the read
at a fixed interval, which catches a value that is zero or out of range only now
and then. The `cpufreq` directory of a CPU is a link to its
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
- Base utilities: `cat`, `tr`, `grep`, `readlink`, `sed`, `awk`, and `sleep` when
  `SAMPLES` is above 1. `get_online_cpus` and the device-tree helpers use `sed`
  and `awk`, so a missing one must not look like missing cpufreq support. They are
  checked through the shared dependency helper, which may install a missing
  package where the image allows it, and which `TESTKIT_IMAGE_ONLY=1` turns off.
  The test skips when a utility is still missing. The device-tree helpers also use
  `od` and `find` to follow phandles; without them a provider cannot be found, and
  the declaration then stands as described under Applicability.

The test changes no module, service, mount or setting, so there is nothing to
clean up on the device.

## Applicability

Only online CPUs are checked, as listed in `/sys/devices/system/cpu/online`. An
offline CPU is ignored. This also keeps the test away from a policy whose CPUs are
all offline: such a policy can stay in sysfs, but every attribute of it then fails
to read. The cpufreq link of an online CPU always leads to an active policy.

An online CPU that has no `cpufreq` directory is judged by the device tree, not by
the missing directory alone. The judgement is the shared helper
`cpufreq_dt_expected_cpu` in `Runner/utils/lib_performance.sh`, called with the CPU's
sysfs directory, the same helper that `CPUFreq_Validation` uses for a whole system.
It reads the CPU's own node (the `/sys/devices/system/cpu/cpu<N>/of_node` link) and
treats the CPU as declared when the node has an `operating-points-v2`,
`operating-points`, `qcom,freq-domain` or `performance-domains` property, a `perf`
entry in `power-domain-names` (an SCMI performance domain), or a `clocks` phandle
that leads to an `arm,scmi` provider (the SCMI cpufreq driver also takes its domain
from there; a plain CPU clock is not taken as DVFS). Only properties are used, so no
board or SoC name is involved and every cpufreq provider that follows these bindings
is covered.

For `qcom,freq-domain`, `performance-domains`, the `perf` power domain and `clocks`,
the helper also follows the phandle to the provider node and looks at its status:

- **Declared:** the platform expects a policy for this CPU, so the missing policy
  fails the test. It cannot turn into a SKIP, and a valid result from another CPU
  cannot hide it. The log then lists the cpufreq provider nodes of the device tree
  with their platform device and bound driver, and the cpufreq related kernel log
  errors, as evidence for the cause. A provider that cannot be found in the tree
  is no proof that cpufreq is off, so it stays declared.
- **Declared, but the provider is disabled:** the provider node, or one of its
  ancestors, has a status other than `okay`. The platform switched cpufreq off for
  that CPU, so it is logged with the property found and not checked.
- **Not declared, or no device-tree node for the CPU:** the CPU is logged and not
  checked, because the platform gives no sign that it expects cpufreq there.

A CPU that goes offline while the test runs can still make its read fail, so do
not run the test together with CPU hotplug tests.

## Usage

```sh
cd Runner
./run-test.sh SoC_Infra_CPU_Current_Freq_Validation
```

It can also be run directly:

```sh
cd Runner/suites/Kernel/Baseport/SoC_Infra_CPU_Current_Freq_Validation
./run.sh
./run.sh --samples 5 --interval 2
```

| Option | Environment | Default | Meaning |
|---|---|---|---|
| `--samples N` | `SAMPLES` | `1` | Read every online CPU N times, 1 to 20. |
| `--interval SECONDS` | `SAMPLE_INTERVAL` | `1` | Seconds to wait between two samples, 0 to 5. Not used when there is one sample. |

The option wins over the environment variable. A value outside the range, a value
that is not a whole number, a missing value or an unknown option is a FAIL, so a
mistyped job parameter is never replaced by a default. The online CPU list is read
again for every sample, because a CPU can go offline in between. The LAVA
definition passes `SAMPLES` and `SAMPLE_INTERVAL` as job parameters.

## Results and logs

All files are written to the directory the test is started from. That is the suite
directory when the test runs through `run-test.sh`, the LAVA definition, or
`./run.sh` inside the suite directory:

| File | Content |
|---|---|
| `SoC_Infra_CPU_Current_Freq_Validation.res` | Final verdict: `PASS`, `FAIL` or `SKIP` |
| `cpu_current_freqs.log` | One `cpu<N> <policy> <freq>` line per checked CPU, with the frequency in kHz (each line starts with `sample<K>` when there is more than one sample); a bad CPU shows as `MISSING_ATTRIBUTE`, `READ_ERROR`, `INVALID_VALUE(<value>)`, `INVALID_LIMITS(min=<value> max=<value>)` or `OUT_OF_RANGE(<value> not in <min>..<max>)` in place of the frequency; a CPU the device tree expects a policy for shows as `cpu<N> NO_CPUFREQ_POLICY(...)`; a SKIP records its reason as the only line |
| `cpu_current_freq_invalid.log` | The lines of `cpu_current_freqs.log` that name a bad reading; written only when the test fails because of one |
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
| FAIL | An online CPU has no cpufreq directory and its device-tree node declares a frequency domain whose provider is enabled or cannot be found. This applies even when other CPUs are valid. |
| FAIL | The list of online CPUs cannot be read, is empty, or holds no CPU number. |
| FAIL | `--samples` or `--interval` is out of range, not a whole number, has no value, or an unknown option is given. |
| FAIL | The report file cannot be created in the current directory. |
| SKIP | No online CPU has a cpufreq directory, and for none of them the device tree declares a usable frequency domain: no domain declared, a disabled provider, or no device-tree node at all. |
| SKIP | A required base utility is missing. |

The value is validated with `is_unsigned_number` exactly as read. Only the trailing
newline is dropped, so embedded or surrounding whitespace makes the value invalid.
The same rule applies to both hardware limits, and the range check always runs.
With more than one sample, a bad reading in any sample fails the test.

The replayed report goes through `log_file_with_label_escaped`, so text read from the
system can never form a LAVA signal on the console. The retained file keeps the
original text.

## LAVA publication

The LAVA definition publishes the result with
`send-to-lava.sh SoC_Infra_CPU_Current_Freq_Validation.res --strict --expected-testcase-id SoC_Infra_CPU_Current_Freq_Validation`.
If `run.sh` exits early and leaves no valid result, the publish step fails instead
of reporting nothing. The step is the last one in the definition, so its failure
status is kept.
