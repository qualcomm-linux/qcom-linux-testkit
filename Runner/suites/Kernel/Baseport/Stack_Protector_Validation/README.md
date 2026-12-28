# Kernel stack protector validation

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

Covers PR43757 (stack buffer overflow protection).

```sh
cd Runner/suites/Kernel/Baseport/Stack_Protector_Validation
./run.sh
cat Stack_Protector_Validation.res
```

- `CONFIG_STACKPROTECTOR` and `CONFIG_STACKPROTECTOR_STRONG` must be `y`. Both
  come from `kernel/configs/hardening.config`, which meta-qcom applies, so a
  FAIL names that fragment. `CONFIG_STACKPROTECTOR_PER_TASK` is reported.
- When LKDTM is available, `REPORT_STACK_CANARY` runs twice from separate
  processes. The default run therefore loads `lkdtm` when it is a module (and
  unloads it again) and writes `REPORT_STACK_CANARY` to its debugfs trigger.
  This type is non-destructive (it only reads the canary and never oopses), so
  it runs by default. PASS needs `ok: stack canaries differ`. A
  global canary fails when `CONFIG_STACKPROTECTOR_PER_TASK=y` and passes
  otherwise; an identical canary or a canary LKDTM could not locate fails.
- The canary check SKIPs, without affecting the configuration results, when
  debugfs or `CONFIG_LKDTM` is unavailable, LKDTM does not offer the type,
  `/dev/kmsg` is not writable (the evidence window starts at a marker written
  there) or the kernel refuses the trigger write (lockdown).

The suite accepts only `--help`. It never runs LKDTM `CORRUPT_STACK`, which
panics the system by design.

The result is written beside `run.sh` as `Stack_Protector_Validation.res`. Evidence is kept under
`results/Stack_Protector_Validation/run-*` in the invocation directory, including the captured boot
log. Only tools already on the image are used, no packages are installed. The
kernel configuration is read from `/proc/config.gz`, `/boot/config-$(uname -r)`
or the running kernel build tree; when none is readable the configuration checks
are reported as unavailable instead of failing.
