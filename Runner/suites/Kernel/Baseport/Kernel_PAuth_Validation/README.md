# Kernel pointer authentication validation

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

Covers PR63178, the kernel side of Armv8.3 pointer authentication (return
address signing in the kernel). User-space PAC exposure (`paca`/`pacg` hwcaps,
per-process keys) is covered by `CPU_Feature_Exposure`, not by this suite.

```sh
cd Runner/suites/Kernel/Baseport/Kernel_PAuth_Validation
./run.sh [--exercise 0|1]
cat Kernel_PAuth_Validation.res
```

- SKIP when the CPUs do not implement address authentication (no `paca` hwcap
  and a complete boot log without the capability), for example Armv8.2 SoCs.
- `CONFIG_ARM64_PTR_AUTH` and `CONFIG_ARM64_PTR_AUTH_KERNEL` must be `y`; they
  default to `y` and need binutils 2.33.1+ or LLD.
- On PAC hardware the boot log must contain `CPU features: detected: Address
  authentication`. CPUs exposing `paca` while the kernel did not enable the
  capability fail.

With `--exercise 1`, on PAC hardware only, the suite triggers LKDTM
`CORRUPT_PAC`. The kernel must trap; `FAIL: survived PAC changes` fails.

## LKDTM exercise

`--exercise 1` (YAML `EXERCISE: "1"`) additionally provokes the protection
through LKDTM (`/sys/kernel/debug/provoke-crash/DIRECT`). It is off by default
because a successful exercise oopses the writing process. The suite:

- SKIPs the exercise unless `kernel.panic_on_oops` and `kernel.panic_on_warn`
  are 0, so the oops or warning cannot panic the board. `debug.config` sets
  `CONFIG_PANIC_ON_OOPS=y`; boot with `oops=continue` or write 0 to
  `/proc/sys/kernel/panic_on_oops` (and `panic_on_warn`) first.
- needs debugfs and `CONFIG_LKDTM` (built in, or `=m`, which the suite loads).
  A module loaded for a crashing type stays loaded until reboot: the oops can
  leave its debugfs file in use, and unloading it could block. LKDTM is not
  enabled by the defconfig or the qcom config fragments, so the exercise
  normally SKIPs on stock images.
- needs a writable `/dev/kmsg`: the evidence window starts at a marker written
  there, and without it nothing is provoked. A trigger write the kernel
  refuses (lockdown or a security module) SKIPs.
- writes the trigger from a child process, so only that child is killed, and
  keeps the kernel log lines produced after the marker as evidence.

An exercise leaves the kernel tainted (`D`). Run it on a dedicated job, not in
the middle of a longer plan.

The result is written beside `run.sh` as `Kernel_PAuth_Validation.res`. Evidence is kept under
`results/Kernel_PAuth_Validation/run-*` in the invocation directory, including the captured boot
log. Only tools already on the image are used, no packages are installed. The
kernel configuration is read from `/proc/config.gz`, `/boot/config-$(uname -r)`
or the running kernel build tree; when none is readable the configuration checks
are reported as unavailable instead of failing.
