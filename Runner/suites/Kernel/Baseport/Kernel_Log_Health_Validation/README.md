# Kernel_Log_Health_Validation

Functional suite. It counts the kernel fault reports of the current boot,
one class at a time, and fails a class whose count is above `--max`:

| Class | Extended regex | Printed by |
|---|---|---|
| `warning` | `WARNING:` | `__warn()` (`kernel/panic.c`), every `WARN*()` |
| `bug` | `BUG:\|kernel BUG at` | `BUG()` (`lib/bug.c`), sleeping-in-atomic, bad page, KASAN and lockup reporters |
| `oops` | `Oops\|Internal error:\|Unable to handle kernel` | `die()` (`arch/arm64/kernel/traps.c`), `die_kernel_fault()` (`arch/arm64/mm/fault.c`) |
| `call-trace` | `Call [Tt]race:` | `dump_backtrace()` (`arch/arm64/kernel/stacktrace.c`), any stack dump |
| `panic` | `Kernel panic` | `panic()` (`kernel/panic.c`) |

```sh
cd Runner/suites/Kernel/Baseport/Kernel_Log_Health_Validation
./run.sh [--max N] [--ignore REGEX] [--context N]
cat Kernel_Log_Health_Validation.res
```

Run it after the suites that exercise the system and before any suite that
floods the kernel log: it judges everything the boot logged up to then.

## Sequence

1. Seed the wall clock (`ensure_reasonable_clock`, then a bounded
   `wait_for_time_sync`), so the printed timestamps match the console. The
   verdict reads no wall-clock time.
2. Read the kernel log of the boot: `dmesg` when its ring still holds the
   boot banner (`Booting Linux on physical CPU` or `Linux version`), else the
   kernel journal of the boot (`journalctl -k -b`), which keeps early boot
   after the ring wraps. Each command and the source are printed.
3. The log must reach the banner. When neither source does, early reports
   are lost and the suite FAILs instead of passing a partial log. A log that
   cannot be read at all (no `dmesg` output, no journal) also FAILs: an
   unreadable log is not a clean one.
4. Drop the lines matching `--ignore` (the count and the first 20 are
   printed as benign), then count every class with the printed `grep -E`.
5. A class above `--max` prints its matching lines (up to 20) and the first
   report with the `--context` lines after it (registers and stack).
   A table `class count limit` and a `collected benign counted` summary
   are printed at the end.

## Parameters

| YAML | Option | Default |
|---|---|---|
| `KERNEL_HEALTH_MAX` | `--max` | 0 |
| `KERNEL_HEALTH_IGNORE` | `--ignore` | empty, every line counts |
| `KERNEL_HEALTH_CONTEXT` | `--context` | 30 |

A single `WARN()` counts once as `warning` and once as `call-trace`.
`--ignore` is for a known, filed report; name its issue in the job.

## Image applicability

Traced at meta-qcom 86333f14 and meta-qcom-distro 330e65e. The suite needs
`dmesg` (`util-linux` in `packagegroup-qcom-test-pkgs`, pulled by
`qcom-multimedia-image.bb`; BusyBox `dmesg` on minimal images) and,
optionally, `journalctl` (systemd, `INIT_MANAGER = "systemd"`). No kernel
option is needed beyond `CONFIG_PRINTK`.

| Image | Verdict |
|---|---|
| base (`qcom-multimedia-image`) | runs |
| overlay (`qcom-multimedia-proprietary-image`, `require qcom-multimedia-image.bb`) | runs, same kernel and userspace |
| debian, ubuntu, centos | runs: `dmesg` is in `util-linux` on all three, `journalctl` in systemd |

## Result

`Kernel_Log_Health_Validation.res` next to `run.sh`; evidence (the whole
log, the counted log, one file per class, `classes.tsv`) under
`./results/Kernel_Log_Health_Validation/` in the working directory, and
every verdict line with its evidence on stdout.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
