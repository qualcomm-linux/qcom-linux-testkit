# Privileged Access Never (PAN) validation

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

Covers PR43759. PAN stops the kernel from dereferencing user memory except
through the uaccess helpers.

```sh
cd Runner/suites/Kernel/Baseport/PAN_Validation
./run.sh [--exercise 0|1]
cat PAN_Validation.res
```

Upstream arm64 has no `CONFIG_ARM64_PAN` any more: the kernel always enables
PAN when the CPU implements it (Armv8.1 and later). The suite therefore checks
the running kernel:

- PASS when the boot log contains `CPU features: detected: Privileged Access
  Never`, or when the CPUs lack PAN and `CONFIG_ARM64_SW_TTBR0_PAN=y` emulates it.
- `CONFIG_ARM64_PAN`, where an older kernel still has it, must be `y`.
  `CONFIG_ARM64_EPAN` is reported for information.
- SKIP when the CPUs do not implement PAN and SW_TTBR0_PAN is off. The message
  names `CONFIG_ARM64_SW_TTBR0_PAN` (set by `arch/arm64/configs/hardening.config`).
- When the kernel log no longer covers early boot, detection is reported as
  unchecked, not failed.

With `--exercise 1` the suite triggers LKDTM `ACCESS_USERSPACE`. The kernel must
fault the read; `FAIL: survived bad read` fails the test.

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

The result is written beside `run.sh` as `PAN_Validation.res`. Evidence is kept under
`results/PAN_Validation/run-*` in the invocation directory, including the captured boot
log. Only tools already on the image are used, no packages are installed. The
kernel configuration is read from `/proc/config.gz`, `/boot/config-$(uname -r)`
or the running kernel build tree; when none is readable the configuration checks
are reported as unavailable instead of failing.
