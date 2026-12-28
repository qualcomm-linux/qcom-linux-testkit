# Branch Target Identification (BTI) validation

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

Covers PR63181. BTI (Armv8.5) restricts indirect branches to marked landing
pads, in the kernel (`CONFIG_ARM64_BTI_KERNEL`) and in BTI-marked user binaries.

```sh
cd Runner/suites/Kernel/Baseport/BTI_Validation
./run.sh
cat BTI_Validation.res
```

- `CONFIG_ARM64_BTI` must be `y`, otherwise the suite fails immediately.
- SKIP when the CPUs do not implement BTI (no `bti` hwcap and no boot
  capability).
- On BTI hardware the boot log must contain `CPU features: detected: Branch
  Target Identification`, and `CONFIG_ARM64_BTI_KERNEL` must be `y`.
  `arch/arm64/Kconfig` hides that option for GCC (GCC bug 106671) and Clang 21
  or later, so on such a kernel this check SKIPs and names the compiler from
  the running config. The user-space check below still runs.
- Guarded user mappings (`bt` in `/proc/<pid>/smaps` VmFlags) for init and the
  test shell pass the user-space check. Without any, that check SKIPs with a
  hint to build user space with `-mbranch-protection=standard`; this is a
  distribution property, not a kernel defect.

The suite accepts only `--help`. The `bti` hwcap is also compared by
`CPU_Feature_Reporting`; this suite adds the kernel capability, configuration
and enforcement checks.

The result is written beside `run.sh` as `BTI_Validation.res`. Evidence is kept under
`results/BTI_Validation/run-*` in the invocation directory, including the captured boot
log. Only tools already on the image are used, no packages are installed. The
kernel configuration is read from `/proc/config.gz`, `/boot/config-$(uname -r)`
or the running kernel build tree; when none is readable the configuration checks
are reported as unavailable instead of failing.
