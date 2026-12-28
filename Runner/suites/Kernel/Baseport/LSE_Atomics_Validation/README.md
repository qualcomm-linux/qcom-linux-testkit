# LSE atomics validation

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

Covers PR78235 (system atomics). Armv8.1 Large System Extensions provide
single-instruction atomics that the kernel patches in at boot.

```sh
cd Runner/suites/Kernel/Baseport/LSE_Atomics_Validation
./run.sh [--stress-seconds N] [--workers N]
cat LSE_Atomics_Validation.res
```

- SKIP when no CPU reports the `atomics` hwcap. Only some CPUs reporting it
  fails, because the kernel then cannot use LSE on any CPU.
- The boot log must contain `CPU features: detected: LSE atomic instructions`.
  LSE support is built into current kernels; legacy
  `CONFIG_ARM64_LSE_ATOMICS`/`CONFIG_ARM64_USE_LSE_ATOMICS` must be `y` where
  present.
- When `stress-ng` is installed it runs the `atomic` stressor with `--verify`
  for `--stress-seconds` (default 10, 0 disables, maximum 600) on `--workers`
  workers (default 0, one per CPU). Verification failures or a timeout fail.
  A missing `stress-ng` or a build without the atomic stressor SKIPs the stress
  check only.

YAML parameters `STRESS_SECONDS` and `WORKERS` map to the two options.

The result is written beside `run.sh` as `LSE_Atomics_Validation.res`. Evidence is kept under
`results/LSE_Atomics_Validation/run-*` in the invocation directory, including the captured boot
log. Only tools already on the image are used, no packages are installed. The
kernel configuration is read from `/proc/config.gz`, `/boot/config-$(uname -r)`
or the running kernel build tree; when none is readable the configuration checks
are reported as unavailable instead of failing.
