# CPU_Boot_Online_Validation

Validate first online transitions for CPUs excluded by `maxcpus` at boot.

On an Arm64 boot with `maxcpus=N` below the present CPU count, the kernel
starts N CPUs and leaves the others present but never started. The check
starts each of them through `/sys/devices/system/cpu/cpuN/online`. For each one
it confirms the CPU reaches the online mask and runs an affinity-bound process
on that CPU. Then it restores the initially offline state. The boot log
(`kernel_boot_log_capture`, journal first) must show exactly N CPUs activated
by SMP (`SMP: Total of N processors activated`) and no earlier start of the
candidates. That proves the transitions are first startups and not ordinary
hotplug.

CPU, SMP, PSCI and hotplug errors the boot already logged are kept as a
baseline and not judged, since some firmware prints notices on every boot
(`psci: [Firmware Bug]: failed to set PC mode`). A boot error naming a
candidate CPU fails the check. After the transitions, only errors absent from
the baseline fail it, together with kernel-wide faults (oops, `WARNING`,
lockups, SError) logged after the baseline (`kernel_fault_scan`).

## Getting a `maxcpus` boot

No published image boots with `maxcpus`. The suite therefore sets it itself
for one boot, through `Runner/utils/lib_bootargs.sh`, and restores the boot
configuration afterwards:

1. **Arm** (`PHASE=arm`, DESTRUCTIVE): reads the present CPUs and picks
   `maxcpus=N`. `--maxcpus auto` (default) uses half the present CPUs, rounded
   down and at least 1. On the usual Qualcomm layouts (CPU 0 up to the first
   cluster boundary in the lower half), the upper clusters then power up for
   the first time after boot. An explicit N outside 1 to present-1 is not offered by the target and SKIPs, naming the offered range. It arms
   the argument through the boot path it detects and publishes
   `CPU_Boot_Online_Validation_Arm`:
   - OSTree: `ostree admin instutil set-kargs --merge --append=maxcpus=N` on
     the default deployment;
   - systemd-boot: a one-shot Type #1 entry that boots the same UKI (Secure
     Boot off) or kernel with the current command line plus `maxcpus=N`;
   - GRUB: a copy of the booted entry with `maxcpus=N`, selected with
     `grub-reboot`.
2. **maxcpus boot** (first `PHASE=verify`): requires `maxcpus=N` on
   `/proc/cmdline`, runs the check above (`--phase check`), then restores the
   boot configuration. It publishes `CPU_Boot_Online_Validation_Args_Boot`.
3. **Restored boot** (second `PHASE=verify`): requires the baseline command
   line, then publishes the verdict of the maxcpus boot as
   `CPU_Boot_Online_Validation`.

The console shows every boot-configuration command and the loader state before
and after each change, the boot arguments, the present and online masks, the
selected CPUs and the affinity execution proof.

`PHASE=check` (the default for workflows without the reboot sequence)
validates the current boot. Without `maxcpus` it SKIPs and reports the masks
before touching any CPU, and it never changes the boot configuration.

## Expected results per image

| Image | Boot chain (packaging) | Expected |
| --- | --- | --- |
| Yocto base and overlay (meta-qcom) | systemd-boot ([qcom-common.inc](https://github.com/qualcomm-linux/meta-qcom/blob/master/conf/machine/include/qcom-common.inc) `EFI_PROVIDER ?= "systemd-boot"`) starts the UKI built by [esp-qcom-image.bb](https://github.com/qualcomm-linux/meta-qcom/blob/master/recipes-kernel/images/esp-qcom-image.bb) (`UKI_CMDLINE` plus `KERNEL_CMDLINE_EXTRA`, no `maxcpus`) | systemd-boot one-shot entry, then PASS or FAIL |
| Yocto catchall (OSTree) | ostree loader entries | OSTree kargs, then PASS or FAIL |
| Debian (qcom-deb-images) | systemd-boot Type #1 entry | systemd-boot one-shot entry, then PASS or FAIL |
| Ubuntu | GRUB | one-boot GRUB entry (`grub-reboot`), then PASS or FAIL |
| CentOS Stream | GRUB; Red Hat systemd ships a udev rule that brings every offline CPU online on its add event ([40-redhat-hotplug.rules](https://github.com/redhat-plumbers/systemd-rhel10/blob/main/rules.d/40-redhat-hotplug.rules), [40-redhat.rules](https://github.com/redhat-plumbers/systemd-rhel9/blob/main/rules.d/40-redhat.rules) on RHEL 9) | SKIP in the arm phase, naming the rule file: that rule owns CPU online state, so a `maxcpus` boot leaves no CPU for a first start |

Other SKIPs name what is missing: Secure Boot on for a UKI (systemd-stub
ignores entry options then), a read-only ESP, a staged or pending OSTree deployment, a single
present CPU, an effective udev rule that writes `online=1` for every CPU add
event (the rule file and lines are printed; an override or `/dev/null` mask in
`/etc` or `/run` disables it, and a line after a `LABEL` or an unconditional
`GOTO`, such as Ubuntu's Hyper-V and Xen `40-vm-hotadd.rules`, is printed as
conditional and does not count), a kernel without `CONFIG_HOTPLUG_CPU`, or a
non-Arm64 target.

## Parameters

| Param | Default | Meaning |
| --- | --- | --- |
| `PHASE` | `check` | `check`, `arm`, `verify`, `restore`; `trigger` is the last YAML step |
| `STATE_DIR` | `/var/lib/testkit/CPU_Boot_Online_Validation` | Must survive the reboots. The arm phase FAILs when it is on tmpfs or ramfs. The PR controller passes its own. |
| `MAXCPUS` | `auto` | Limit the arm phase sets |
| `REBOOT_DELAY` | `20` | Seconds between the trigger step returning and the reboot |
| `REBOOT_CYCLES` | `2` | Fixed: the maxcpus boot, then the restored boot |

## Running it

The YAML declares `testkit: {reboot: {mode: warm, minutes: 10, cycles: REBOOT_CYCLES}}`.
The PR controller therefore runs it as an isolated job: arm, a login boot,
verify, a login boot, verify. Other workflows need the same layout: the arm
action and the first verify action with `skip: true` timeouts, each followed
by a login boot without reset, then the final verify. Its
`CPU_Boot_Online_Validation` result decides. Keep the definition out of the
unrestricted consolidated job, which must boot all CPUs for its other tests.

Standalone, as root:

```sh
./run.sh --phase arm && ./run.sh --phase trigger
# after the reboot
./run.sh --phase verify && ./run.sh --phase trigger
# after the next reboot
./run.sh --phase verify
```

Only the `LoaderEntryOneShot` and GRUB `next_entry` selections are consumed
by the boot loader, so they last one boot. The OSTree kargs and the
`loader.conf` `default` fallback persist until the first verify phase
restores them. A target that does not come back to Linux after the arm (or a
job cancelled before the first verify) keeps `maxcpus=N` on every boot
until `./run.sh --phase restore` runs on its next Linux boot, or the image is
reflashed.

The check restores the initially offline CPUs, so a rerun on the same boot can
no longer prove first startup and SKIPs. Kernel capability conflicts stay
failures with evidence, and they are not retried into PASS. `nr_cpus` is a
different hard limit and does not replace `maxcpus`. Evidence is kept under
`results/CPU_Boot_Online_Validation/run-*`, and the console carries all of it.

Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause
