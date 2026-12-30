# Early_Memtest_Validation

Validate the kernel's early memory test. With `CONFIG_MEMTEST` and `memtest=N`
on the kernel command line, the kernel writes and verifies N patterns over all
free memory before the other CPUs start (arm64: `arch/arm64/mm/init.c`
`early_memtest()`), reserves every range that fails and reports the reserved
size as `EarlyMemtestBad` in `/proc/meminfo` (`mm/memtest.c`,
`fs/proc/meminfo.c`).

## What is judged

| Check | Kernel source |
| --- | --- |
| `early_memtest: # of tests: N` equals the expected count (`PATTERNS`, default the `memtest=` value) | `mm/memtest.c` `early_memtest()` |
| N passes ran (a pass is one run of range lines with the same pattern) | `do_one_pass()` |
| the passes follow the pattern table, `patterns[(N-1) % 17]` first, the zero pattern last | `early_memtest()` loop, `patterns[]` (17 entries, entry 0 must be 0) |
| every pass covered the same bytes, and the first pass covered more than 0 (MiB printed) | `for_each_free_mem_range()` |
| no `bad mem addr` line | `reserve_bad_mem()` |
| `EarlyMemtestBad: 0 kB` in `/proc/meminfo` | `memtest_report_meminfo()` |

The kernel prints `cpu_to_be64(pattern)`, so the one asymmetric table entry
`0x7a6c7258554e494c` appears as `4c494e5558726c7a` on arm64.

A bare `memtest` runs all 17 patterns. The kernel parses the value with
`kstrtouint(arg, 0, ...)`, so decimal, `0x` hex and leading-zero octal are
accepted. `memtest=0` disables the test.

## Boot arguments

The suite validates the boot the job configured and never changes the
bootloader or kernel command line. On meta-qcom images the command line is
built into the UKI: `recipes-kernel/images/esp-qcom-image.bb`
(`UKI_CMDLINE` plus `KERNEL_CMDLINE_EXTRA`). A memtest boot needs an image
built with, for example, `KERNEL_CMDLINE_EXTRA:append = " memtest=4"`, or a
kernel booted with that argument by the lab. Without `memtest=` on
`/proc/cmdline` the suite SKIPs with that hint, since the boot argument is
opt-in. Run it first after the memtest boot, before other suites fill the
kernel log. The boot log comes from `journalctl -k -b` when available, which
keeps early boot after the dmesg ring wraps.

## Image applicability

| Image | CONFIG_MEMTEST | Source |
| --- | --- | --- |
| Yocto base and overlay (linux-qcom-next) | y | meta-qcom `recipes-kernel/linux/linux-qcom-next_git.bb` starts from the kernel `arch/arm64/configs/defconfig` (`CONFIG_MEMTEST=y`) and merges hardening, prune, qcom and bsp-additions fragments, none of which disables it |
| Debian, Ubuntu, CentOS Stream (qcom-next kernel) | read at runtime | a kernel without the option SKIPs with the config line or the kernel's "Unknown kernel command line parameters" line as proof |

## Results

| Case | Result |
| --- | --- |
| kernel without CONFIG_MEMTEST | SKIP (feature absent, kernel config) |
| no `memtest=` or `memtest=0` | SKIP (opt-in boot argument off) |
| malformed `memtest=` value, kernel rejected it | FAIL |
| boot log no longer covers early boot | FAIL (run the suite first) |
| any check above fails | FAIL, with the memtest lines, per-pass bytes and bad ranges on the console |

## Usage

```
./run.sh [--patterns N]
```

Evidence is kept under `results/Early_Memtest_Validation/run-*`. The result is
`Early_Memtest_Validation.res`.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
