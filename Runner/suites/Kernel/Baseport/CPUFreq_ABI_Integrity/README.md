# CPUFreq_ABI_Integrity

Functional suite. For each `/sys/devices/system/cpu/cpufreq/policy*` that has an
online CPU it checks:
related/affected CPU membership and the `cpuN/cpufreq` links, positive
`cpuinfo_*`/`scaling_*` limits in order, `scaling_cur_freq` within the cpuinfo
range, the governor listed in `scaling_available_governors`, a sorted unique
in-range frequency table and, unless `--no-negative`, rejection of an invalid
governor name and a non numeric limit, and sane clamping of out-of-range
limits. Original governor and limits are restored on exit.

Usage: `./run.sh [--no-negative]` (YAML param `NEGATIVE`, default 1).

## Online policies only

A policy whose CPUs are all offline stays in sysfs, but the kernel refuses to
read its attributes, so judging it would report a fault that is not one. Such a
policy is recorded as SKIP and not checked. A policy counts as online when
`cpufreq_policy_cpu` finds an online CPU in its `affected_cpus`. When the
policy cannot be read at all, the `cpuN/cpufreq` link of each online CPU
decides: a policy that an online CPU links to is still checked, so a broken
policy is reported as a failure and not hidden as offline. The list of online
CPUs must be readable, otherwise the policies cannot be told apart and the
test fails.

## Frequency table

`scaling_available_frequencies` is optional, many drivers do not expose it, and
a policy without it is not checked for a table. A table that is exposed has to
be sound:

- a table that exists but cannot be read is a failure, not an empty table;
- an empty table is a failure;
- every entry must be a whole number from 1 to 12 digits, so a value such as
  `0`, `abc` or a number too long for the shell is a failure;
- every entry must lie within `cpuinfo_min_freq`..`cpuinfo_max_freq`, and two
  neighbouring entries must differ.

The list is split on whitespace without glob expansion. A bad entry is shown with
every character outside `A-Z a-z 0-9 . _ -` replaced by `?`, so a value read from
the system can never reach the job log as a LAVA signal.

## Variants

| YAML | Run | Writes policy attributes |
|---|---|---|
| `CPUFreq_ABI_Integrity.yaml` | `./run.sh` | Yes, invalid-write checks, original settings restored |
| `CPUFreq_ABI_Integrity_Passive.yaml` | `./run.sh --no-negative` | No, read-only |

Use the passive variant on images where cpufreq controls must not be touched.
Both publish the result of `CPUFreq_ABI_Integrity.res`.

## Results

SKIP: no policy and no devicetree DVFS declaration, a policy without an online
CPU, or a policy without a readable `scaling_governor`. A run is SKIP when every
policy was skipped. FAIL: any violated expectation, a DVFS CPU without a policy,
or an unreadable list of online CPUs. Build: base.
