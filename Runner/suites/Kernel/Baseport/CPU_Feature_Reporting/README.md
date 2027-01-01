# CPU_Feature_Reporting

Validates the Arm64 CPU features the kernel reports in `/proc/cpuinfo`, and
CPU affinity, on Yocto, Debian, Ubuntu and CentOS, including shell-only
ramdisks. Yocto uses the image-provided tools. On Debian, Ubuntu and CentOS a missing required command is installed through the shared package provider (`Runner/config/pkg_command_map.conf`); a command that is still missing produces SKIP. The suite never compiles a helper or changes CPU online
state, and needs no python3.

The suite discovers online CPUs, requires one complete `Features` entry for
each, with well-formed unique flags, and the same system-wide userspace
feature set on every CPU. Arm64 reports sanitized system capabilities here, so
different physical CPU identities are allowed. `--expect` asserts that named
flags are present or absent. With `taskset`, a trivial shell is run pinned to
every online CPU permitted by the process cpuset, without treating excluded
CPUs as broken. The online CPU population must not change during the run.

HWCAP bits against the ID register fields and `/proc/cpuinfo`, MIDR against
sysfs `regs/identification`, PAC, SVE/SME and the KVM vCPU view are checked by
[CPU_Feature_Exposure](../CPU_Feature_Exposure/README.md). Plans run the two
suites side by side.

| Option | Default | Meaning |
|---|---|---|
| `--timeout` | `60` | Bound each affinity and diagnostic command, 1 through 600 seconds |
| `--expect` | unset | Comma-separated `present:flag` or `absent:flag` expectations using `/proc/cpuinfo` names |
| `--help` | | Show options without executing checks |

Expectations come from the user or CI job, not from a board or SoC table.

From this suite directory:

```sh
./run.sh
./run.sh --timeout 30
./run.sh --expect present:asimd
./run.sh --expect present:sve,absent:sme --timeout 30
./run.sh --help
```

The expectation examples are assertions, not defaults. They FAIL if the running
system reports a different feature set.

Required tools are `sh`, `awk`, `cat`, `tr`, `sort`, `grep` and the normal Runner
bootstrap utilities. Without `taskset` the affinity check is not run, and
`lscpu` output is kept as a diagnostic when installed; both are logged, not
recorded as results.

PASS means the reporting assertions completed. Unsupported architecture or
missing procfs SKIPs the suite. Malformed arguments, an incomplete online-CPU
feature inventory, failed explicit expectations, a CPU that cannot run a pinned
shell or a changed online CPU population produce FAIL.

Artifacts stay under `./results/CPU_Feature_Reporting/run-*`. The result is
`./CPU_Feature_Reporting.res`. Files include `cpuinfo.log`, `features.tsv` and
bounded command logs.

Public ABI reference:
[Arm64 CPU reporting](https://github.com/torvalds/linux/blob/master/arch/arm64/kernel/cpuinfo.c).

Yocto parameters:

| Parameter | Default | CLI option |
| --- | --- | --- |
| `TIMEOUT` | `60` | `--timeout` |
| `EXPECT` | `null` | `--expect` |

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

## Image applicability

Traced at meta-qcom 57fe715f and meta-qcom-distro 6e214da. Every image runs
the linux-qcom 6.18 kernel (`recipes-kernel/linux/linux-qcom_6.18.bb`, SRCREV
76cf458b). It is configured from `defconfig`, `kernel/configs/hardening.config`,
`arch/arm64/configs/prune.config` and `arch/arm64/configs/qcom.config`. Two
builds add fragments:

- debug (`ci/debug.yml`, `DEBUG_BUILD = "1"`): `kernel/configs/debug.config`
  and `arch/arm64/configs/qcom_debug.config`;
- RT (`linux-qcom-rt_6.18.bb`): `arch/arm64/configs/rt.config`.

The base image is `qcom-multimedia-image`. The overlay image is
`qcom-multimedia-proprietary-image`, which does `require
qcom-multimedia-image.bb`, so userspace is the same on both. The distro sets
`INIT_MANAGER = "systemd"` in `conf/distro/include/qcom-base.inc`.

| Image | Verdict | Packaging |
|---|---|---|
| base | runs | `lscpu` and `taskset` from `util-linux` (`packagegroup-qcom-test-pkgs`) |
| overlay | runs | as base |
| debug | runs | as base |
| RT | runs | as base |
