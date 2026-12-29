# Shadow Call Stack (SCS) validation

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

Covers PR54738. With SCS each task keeps return addresses on a separate shadow
stack, so a stack overflow cannot redirect a function return.

```sh
cd Runner/suites/Kernel/Baseport/Shadow_Call_Stack_Validation
./run.sh [--exercise 0|1]
cat Shadow_Call_Stack_Validation.res
```

- `CONFIG_SHADOW_CALL_STACK` must be `y`. It is set by
  `arch/arm64/configs/hardening.config`, which meta-qcom does not apply, and
  needs GCC 12+ or Clang (`-fsanitize=shadow-call-stack`). Current meta-qcom
  images therefore FAIL with a message naming the option and fragment.
- `/proc/meminfo` must report `ShadowCallStack:` with a non-zero size, proving
  the shadow stacks are allocated. 0 kB passes only with
  `CONFIG_DYNAMIC_SCS=y` on CPUs with address authentication or BTI, the
  cases in which `arch/arm64/kernel/pi/map_kernel.c` leaves dynamic SCS off:
  PAC protects return addresses instead, and BTI (with
  `CONFIG_ARM64_BTI_KERNEL=y`) needs the `PACIASP` landing pads that dynamic
  SCS would patch. Each feature is taken from its boot capability line, or
  from the `paca` or `bti` hwcap in `/proc/cpuinfo` once the boot messages
  have left the kernel log; when neither can tell, a warning is logged
  instead of a FAIL. 0 kB after the boot log reports "Enabling dynamic
  shadow call stack" fails.
- A missing meminfo entry with SCS enabled, or a malformed value, fails.

With `--exercise 1` the suite triggers LKDTM `CFI_BACKWARD`. `ok: control flow
unchanged` (SCS) or a trap (PAC) passes; `FAIL: stack return address was
redirected` fails.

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

The result is written beside `run.sh` as `Shadow_Call_Stack_Validation.res`. Evidence is kept under
`results/Shadow_Call_Stack_Validation/run-*` in the invocation directory, including the captured boot
log. Only tools already on the image are used, no packages are installed. The
kernel configuration is read from `/proc/config.gz`, `/boot/config-$(uname -r)`
or the running kernel build tree; when none is readable the configuration checks
are reported as unavailable instead of failing.
