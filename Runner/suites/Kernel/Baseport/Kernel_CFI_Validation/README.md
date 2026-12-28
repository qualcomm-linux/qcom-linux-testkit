# Kernel control-flow integrity (kCFI) validation

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

Covers PR54736 (CFI for the kernel and loadable modules). kCFI checks the type
of every indirect call target, so a corrupted function pointer traps.

```sh
cd Runner/suites/Kernel/Baseport/Kernel_CFI_Validation
./run.sh [--exercise 0|1]
cat Kernel_CFI_Validation.res
```

- `CONFIG_CFI=y` (or `CONFIG_CFI_CLANG=y` on kernels with the older name) must
  be set, and `CONFIG_CFI_PERMISSIVE` must be off so violations trap rather than
  warn. The compiler from `CONFIG_CC_VERSION_TEXT` is reported.
- `kernel/configs/hardening.config` requests `CONFIG_CFI=y`, but Kconfig hides
  it unless the compiler supports `-fsanitize=kcfi`. When the option is absent
  for that reason (for example a GCC build, as meta-qcom uses) the suite SKIPs
  and names the compiler. `CONFIG_CFI=n` with a capable compiler FAILs and names
  the fragment.
- Modules share the kernel's CFI type hashes because they are built with the
  same flags. Out-of-tree or unsigned modules (taint `O`/`E`) are listed as a
  warning because the suite cannot prove how they were built.
- SKIP when no kernel configuration is readable.

With `--exercise 1` the suite triggers LKDTM `CFI_FORWARD_PROTO`. The kernel
must trap; `FAIL: survived mismatched prototype` fails. With
`CONFIG_CFI_PERMISSIVE=y`, already a FAIL, the exercise is not run because the
violation would only warn.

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

The result is written beside `run.sh` as `Kernel_CFI_Validation.res`. Evidence is kept under
`results/Kernel_CFI_Validation/run-*` in the invocation directory, including the captured boot
log. Only tools already on the image are used, no packages are installed. The
kernel configuration is read from `/proc/config.gz`, `/boot/config-$(uname -r)`
or the running kernel build tree; when none is readable the configuration checks
are reported as unavailable instead of failing.
