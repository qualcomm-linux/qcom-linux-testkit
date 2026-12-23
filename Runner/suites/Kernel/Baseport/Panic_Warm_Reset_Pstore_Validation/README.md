Copyright (c) Qualcomm Technologies, Inc. and/or its subsidiaries.
SPDX-License-Identifier: BSD-3-Clause

# Panic_Warm_Reset_Pstore_Validation

Validates recovery from a kernel panic: with crash dumps disabled, a panic
must warm reset the target back into Linux, and the panic must be recorded in
the persistent store (pstore).

The test resets the target, so it runs in two phases that share one state
directory (`--state-dir`, which must survive the reset).

`--phase arm` (default):

- needs root, a writable `/proc/sysrq-trigger` and the qcom_scm
  `download_mode` parameter, otherwise it reports SKIP;
- sets `download_mode=off`, so boot firmware reboots instead of entering
  crash dump mode, and `kernel.panic` to `--panic-timeout`, so the panic
  resets the target; a write the parameter rejects, one that reads back
  another value, or one the kernel logs as not taken, is a FAIL. The
  parameter reads back the kernel's cached value, so the applied register
  state is not known;
- records and prints the SDI state (see below), the pstore panic writer
  and the console sequence the panic must print. For `efi_pstore` the
  writer is UEFI SetVariable: the EFI runtime service, or the qcom
  uefisecapp TZ app on QSEECOM platforms, named when its
  `qcom_qseecom.uefisecapp` auxiliary device is bound. The console shows
  `Kernel panic - not syncing`, then `Rebooting in N seconds..` and the
  restart; the pstore record is written between the two lines and prints
  nothing itself;
- with the `efi_pstore` backend (the kernel log's `pstore: Registered <name>
  as persistent store backend` line, or `/sys/module/pstore/parameters/backend`
  when the boot's kernel log no longer reaches the boot banner, since the
  parameter also holds a `pstore.backend=` request that never registered),
  writes a testkit probe UEFI variable through efivarfs with the attributes
  efi_pstore uses (non-volatile, boot service and runtime access), remounting
  a read-only efivarfs read-write for the write and back afterwards;
- writes a unique marker to the kernel log, after making the journal
  persistent (see below), and records the boot ID, uptime, command line and
  pstore records;
- reports PASS and then, `--delay` seconds later, triggers a panic with
  `echo c > /proc/sysrq-trigger` from a detached process, so the result is
  published before the target goes down.

`--phase verify`, in the next boot:

- requires a new boot ID;
- requires `download_mode` to be back at the kernel command line default;
- requires a pstore crash record (`dmesg-<backend>-<id>` in
  `/sys/fs/pstore`, or `dmesg.txt` archived by systemd-pstore in
  `/var/lib/systemd/pstore`) holding the marker and the panic message; console
  records (`console-<backend>-<id>`), which a clean reboot leaves as well, do
  not count. Without a registered pstore backend (no `efi_pstore` or ramoops)
  this check is a SKIP. When there is no record:
  - SKIP when the backend keeps no crash dump records: ramoops with a
    `record_size` of 0, or with console, ftrace and pmsg zones that fill its
    region (read from `/sys/module/ramoops/parameters` in the arm phase);
  - FAIL that the backend could not write it when the panic path's
    `pstore: backend (<name>) writing error` message is found. It is printed
    when journald writes nothing more, so it is looked for in the armed
    boot's pstore console records and in its journal;
  - SKIP for `efi_pstore` when the probe variable is gone: the UEFI variable
    store does not keep runtime writes across a reset;
  - FAIL for `efi_pstore` when the arm phase could not write the probe
    (efivarfs unavailable, read-only or the write rejected) or efivarfs is
    not mounted now: no record was kept, and the probe cannot show that the
    store drops runtime writes;
  - FAIL otherwise, naming a probe that survived the reset;
- deletes the probe variable, clearing its immutable flag with `chattr -i`,
  also when the phase ends early.

The verify phase reads the armed boot's kernel log from the journal, so the
arm phase makes the journal persistent before it writes its marker: it creates
`/var/log/journal` when it is missing, runs `journalctl --flush`, writes the
marker and runs `journalctl --sync`. On images whose `/var/log` is a RAM
filesystem (Yocto links it into a tmpfs `/var/volatile`), it binds
`<state-dir>/journal` on `/var/log/journal` through a mount unit in
`/etc/systemd/system`, so the following boots keep their journal there too.
The filesystem of the directory that holds `/var/log/journal` decides as
well, because the bind of an earlier reset suite in the same boot makes the
journal directory itself look persistent; the unit is restarted for this
state directory and the bind is checked before the marker is written. The
unit only mounts while `<state-dir>/journal` exists
(`ConditionPathIsDirectory`). The verify phase removes that unit, and so does
an arm phase that did not trigger its reset; the bind ends with that boot. A
created `/var/log/journal` is left in place. The image owns the journal mount
when the unit file exists without the testkit header line, when systemd loads
the unit from another file, or when `/var/log/journal` is already a mount of
something other than a testkit state directory journal. Nothing is bound
then, the log says why, and the journal is used as the image keeps it. Only a
unit file with the testkit header is ever removed.

`qcom_scm` requests the disable of the firmware's watchdog debug and secure
debug image (SDI) only at probe, when the boot-time download mode (the
`qcom_scm.download_mode=` command line value, else the built-in default) is
off or the `qcom,scm` devicetree node has `qcom,sdi-enabled`. A runtime
`download_mode=off` rewrites only the download-mode bits. The arm phase
therefore reports SDI `disabled` (the disable was requested at probe; its
result is not logged) or `firmware-default`; with `firmware-default`, a
watchdog bite may still go through SDI, if the firmware enabled it.

When arm does not trigger the panic (SKIP or FAIL), `--fallback-reboot 1`
reboots the target anyway, so a job that waits for the next boot proceeds;
verify then reports SKIP with the arm reason. Arm restores `download_mode`
and `kernel.panic` itself when it does not panic.

## Usage

```sh
./run.sh --phase arm
# wait for the target to boot again, then from the same directory:
./run.sh --phase verify
```

| Option | Default | Meaning |
|---|---|---|
| `--phase` | `arm` | `arm` or `verify` |
| `--state-dir` | `./results/Panic_Warm_Reset_Pstore_Validation/state` | State shared by both phases |
| `--delay` | `15` | Seconds between the arm result and the panic |
| `--panic-timeout` | `5` | `kernel.panic` seconds before the reset |
| `--fallback-reboot` | `1` | `1` reboots when arm does not panic |

The YAML declares `testkit: reboot: mode: warm`, which makes the LAVA CI run
the arm phase, wait for the target to boot again without a power reset and run
the verify phase with the same `STATE_DIR`.

Evidence is written to `./results/Panic_Warm_Reset_Pstore_Validation/run-*`
and the result to `./Panic_Warm_Reset_Pstore_Validation.res`.

## Triage

Compare the armed boot's console with the expected sequence the arm phase
printed. When the console stops after `Kernel panic - not syncing` without
`Rebooting in N seconds..`, the panic never reached its restart: a step
of the panic path did not return, the pstore writer being one candidate.
If the boot firmware then
enters RAM dump mode, a watchdog bite went through SDI, which the arm
phase reported as `firmware-default`; it is not a `download_mode` failure.
A job waiting for the next boot then times out, and the verify phase runs
only after a power cycle.

## Known issues

- iq-9075-evk (Lemans): booted with `qcom_scm.download_mode=1`, the panic
  never prints `Rebooting in`, and about 42 s later a watchdog bite goes
  through SDI and XBL enters RAM dump mode. Tracked as
  [qualcomm-linux/kernel#1773][kernel-1773].

[kernel-1773]: https://github.com/qualcomm-linux/kernel/issues/1773

## Image applicability

Traced at meta-qcom 57fe715f and meta-qcom-distro 6e214da. Every image runs
the linux-qcom 6.18 kernel (`recipes-kernel/linux/linux-qcom_6.18.bb`, SRCREV
76cf458b). It is configured from `defconfig`, `kernel/configs/hardening.config`,
`arch/arm64/configs/prune.config` and `arch/arm64/configs/qcom.config`. Two
builds add fragments:

- debug (`ci/debug.yml`, `DEBUG_BUILD = "1"`): `kernel/configs/debug.config`
  and `arch/arm64/configs/qcom_debug.config`;
- RT (`linux-qcom-rt_6.18.bb`): `arch/arm64/configs/rt.config`.

The base image is `qcom-multimedia-image`. The overlay image is
`qcom-multimedia-proprietary-image`, which does `require
qcom-multimedia-image.bb`, so userspace is the same on both. The distro sets
`INIT_MANAGER = "systemd"` in `conf/distro/include/qcom-base.inc`.

| Image | Verdict | Packaging |
|---|---|---|
| base | runs | `CONFIG_PSTORE_RAM=m`, `CONFIG_MAGIC_SYSRQ=y` (`defconfig`); `journalctl` from systemd |
| overlay | runs | as base |
| debug | runs | as base; `debug.config` sets `CONFIG_PANIC_TIMEOUT=0`, and the suite writes `kernel.panic` itself |
| RT | runs | as base; `rt.config` changes no option used here |

The ramoops region comes from the board devicetree. A board with no pstore
backend gives SKIP, and the SKIP names the missing backend.
