# Early_Memory_Test_Validation

Validate the kernel's early memory test. With `CONFIG_MEMTEST` and `memtest=N`
on the kernel command line, the kernel writes and verifies N patterns over all
free memory before the other CPUs start (arm64: `arch/arm64/mm/init.c`
`early_memtest()`), reserves every range that fails and reports the reserved
size as `EarlyMemtestBad` in `/proc/meminfo` (`mm/memtest.c`,
`fs/proc/meminfo.c`).

The test reads /proc/cmdline, /proc/meminfo, the kernel config and the current
boot log (`journalctl -k -b`, which keeps early boot after the dmesg ring
wraps, falling back to `dmesg`) with image-provided shell tools only and never
installs packages. Logs are retained under
`results/Early_Memory_Test_Validation/run-*` and the result is
`Early_Memory_Test_Validation.res` in the working directory. The console
prints the command line, the memtest kernel lines, the bytes of every pass and
the `EarlyMemtestBad` line.

## What is judged

| Check | Kernel source |
| --- | --- |
| `early_memtest: # of tests: N`, announced once, equals the expected count (`--expected-passes`, default the `memtest=` value) | `mm/memtest.c` `early_memtest()` |
| N passes ran (a pass is one run of range lines with the same pattern) | `do_one_pass()` |
| the passes follow the pattern table, `patterns[(N-1) % 17]` first, the zero pattern last | `early_memtest()` loop, `patterns[]` (17 entries, entry 0 must be 0) |
| every pass covered the same bytes, and the first pass covered more than 0 (MiB printed) | `for_each_free_mem_range()` |
| no `bad mem addr` line | `reserve_bad_mem()` |
| exactly one well-formed `EarlyMemtestBad: 0 kB` line in `/proc/meminfo` | `memtest_report_meminfo()` |

The kernel prints `cpu_to_be64(pattern)`, so the one asymmetric table entry
`0x7a6c7258554e494c` appears as `4c494e5558726c7a` on arm64. A bad range
found in one pass is reserved, so later passes may cover less only when a
`bad mem addr` line was printed.

A bare `memtest` runs all 17 patterns. The kernel parses the value with
`kstrtouint(arg, 0, ...)`, so decimal, `0x` hex and leading-zero octal up to
`UINT_MAX` are accepted. `memtest=0` disables the test.

## Options

Run `./run.sh --help` for options. Supply expected values from the build or
job, never derive them from the running target being checked.

| Option | Default | Purpose |
| --- | --- | --- |
| `--phase` | `check` | `check`, `arm`, `verify`, `restore`; `trigger` is the last YAML step (below) |
| `--state-dir` | `/var/lib/testkit/Early_Memory_Test_Validation` | State kept across the reboots. The arm phase FAILs when it is on tmpfs or ramfs. |
| `--memtest` | `2` | Pattern count the arm phase sets as `memtest=N` (1 to 17). The default runs the all-ones pass, then the all-zeros pass, so every bit is flipped both ways. Each further pattern adds about one pass over the free memory to the boot time. |
| `--reboot-delay` | `20` | Seconds between `trigger` returning and the reboot |
| `--expected-passes` | the `memtest=` value | Pattern count the kernel must have run |

## Boot arguments and phases

On meta-qcom images the command line is built into the UKI:
[esp-qcom-image.bb](https://github.com/qualcomm-linux/meta-qcom/blob/master/recipes-kernel/images/esp-qcom-image.bb)
(`UKI_CMDLINE` plus `KERNEL_CMDLINE_EXTRA`), and no published image adds
`memtest`. The suite therefore sets it itself for one boot, through
`Runner/utils/lib_bootargs.sh`, and restores the boot configuration
afterwards:

1. `arm` (DESTRUCTIVE) records the boot ID and the command line and prints
   the loader state. It then arms `memtest=N` through the boot path it
   detects at run time, and publishes `Early_Memory_Test_Validation_Arm`:
   - OSTree (`/run/ostree-booted`): `ostree admin instutil set-kargs --merge
     --append=memtest=N` on the default deployment, checked in its loader
     entry;
   - systemd-boot (`LoaderInfo`), with Secure Boot off for a UKI: a Type #1 entry
     `loader/entries/testkit-bootargs.conf` beside the booted UKI or Type #1
     entry, with the same image and the current command line plus
     `memtest=N`. It is selected for the next boot with
     `bootctl set-oneshot` (or an efivarfs `LoaderEntryOneShot` write). When
     EFI variables cannot be written, `default` in `loader.conf` selects it
     instead, and the restore puts `loader.conf` back;
   - GRUB: a copy of the entry that booted (a BLS entry when `grub.cfg` reads
     them, else a menuentry in `custom.cfg`) with `memtest=N`, selected with
     `grub-reboot`.
2. The first `verify`, on the memtest boot, requires a new boot ID and
   `memtest=N` on `/proc/cmdline`. It runs the checks above (`--phase check`),
   then restores the boot configuration and publishes
   `Early_Memory_Test_Validation_Args_Boot`.
3. The second `verify`, on the boot after it, requires the baseline command
   line. It then publishes the verdict of the memtest boot as
   `Early_Memory_Test_Validation`.
4. `trigger`, the last YAML step, reboots in the background only when this
   boot's phase left a reboot pending.

Every boot-configuration command and the loader state before and after each
change are printed. `check` (default) validates the current boot. It never
changes the boot configuration, and it SKIPs when the boot has no
`memtest=N`. A boot built with the argument, for example
`KERNEL_CMDLINE_EXTRA:append = " memtest=4"`, needs `check` only, run first
after that boot. `restore` undoes an armed configuration.

Only the `LoaderEntryOneShot` and GRUB `next_entry` selections are consumed
by the boot loader, so they last one boot. The OSTree kargs and the
`loader.conf` `default` fallback persist until the first verify phase
restores them. A target that does not come back to Linux after the arm (or a
job cancelled before the first verify) runs the memory test on every boot
until `./run.sh --phase restore` runs on its next Linux boot, or the image is
reflashed.

The arm phase SKIPs, and names what is missing, in these cases:

- the kernel lacks `CONFIG_MEMTEST`;
- the boot came through neither OSTree, systemd-boot nor a GRUB whose
  `grub.cfg` consumes `next_entry`;
- Secure Boot is on and the booted entry is a UKI, because systemd-stub then
  ignores entry options;
- the ESP is read-only;
- an OSTree deployment is pending;
- the image already sets another `memtest` value.

Standalone, as root:

```
./run.sh --phase arm && ./run.sh --phase trigger
# after the reboot
./run.sh --phase verify && ./run.sh --phase trigger
# after the next reboot
./run.sh --phase verify
```

The YAML declares `testkit: {reboot: {mode: warm, minutes: 15, cycles: REBOOT_CYCLES}}`
(`REBOOT_CYCLES: 2`). The PR controller therefore runs arm, a login boot,
verify, a login boot, verify. Other workflows need the same layout, with
`skip: true` timeouts on the arm action and the first verify action. Only
early free-memory ranges are tested, so this does not claim coverage of all
installed RAM. The suite runs no userspace memory stress tool (see
`Memory_Pattern_Verify_Validation`). When a printk-timestamped log is
available, the console prints the kernel time from the first to the last
pattern line.

## Image applicability

| Image | CONFIG_MEMTEST | Source |
| --- | --- | --- |
| Yocto base and overlay (linux-qcom-next) | y | meta-qcom `recipes-kernel/linux/linux-qcom-next_git.bb` starts from the kernel `arch/arm64/configs/defconfig` (`CONFIG_MEMTEST=y`) and merges hardening, prune, qcom and bsp-additions fragments, none of which disables it |
| Yocto catchall (OSTree) | y (same kernel recipe) | the arm phase uses OSTree kargs |
| Debian (qcom-next kernel, systemd-boot Type #1 entry) | read at runtime | the arm phase clones the booted entry |
| Ubuntu, CentOS Stream (qcom-next kernel, GRUB) | read at runtime | the arm phase writes a one-boot GRUB entry (Ubuntu: `custom.cfg` menuentry; CentOS: BLS entry) selected with `grub-reboot` |

A kernel without the option SKIPs, with the config line or the kernel's
"Unknown kernel command line parameters" line as proof.

## Results

| Case | Result |
| --- | --- |
| kernel without CONFIG_MEMTEST (config `n` or absent, or `memtest` listed as an unknown parameter when no config is readable) | SKIP (feature absent, kernel config) |
| no `memtest=` or `memtest=0` | SKIP (opt-in boot argument off) |
| `CONFIG_MEMTEST=y` but the kernel lists `memtest` as an unknown parameter | FAIL |
| malformed `memtest=` value, or the kernel rejected it (`Malformed early option`) | FAIL |
| `/proc/cmdline` unreadable, or the boot log no longer covers early boot | FAIL (run the suite first after the boot) |
| `EarlyMemtestBad` missing, malformed or nonzero after the test ran | FAIL |
| any check in "What is judged" fails | FAIL, with the memtest lines, per-pass bytes and bad ranges on the console |

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
